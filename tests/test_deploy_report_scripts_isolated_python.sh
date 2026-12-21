#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# The deploy, revert and reporting scripts run their inline Python with -I (#675), so a
# json.py (or re.py, glob.py, ...) in the repository being worked on is never loaded in
# place of the standard library one. Each case runs a script from a repository full of
# such stand-ins, and checks its answer as well as the absence of an import: several of
# these scripts fall back to a default when their Python fails.
#
# ci-watch.sh is not here: it sources the issue layer, whose own calls #670's other
# sub-tasks convert. test_ci_watch.sh covers its behaviour.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$ROOT/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export IMPORTED="$T/imported"
REPO="$T/repo"; mkdir -p "$REPO" "$T/bin"; cd "$REPO" || exit 1
git init -q -b main .
git config user.email t@example.com; git config user.name t
cat > .autocoder.json <<'JSON'
{"issueSource": "file", "revertBreaker": "off", "spotCheck": {"securityPaths": ["x"]},
 "environments": [{"name": "staging", "requires": "green"},
                  {"name": "host", "requires": "integration", "deploy": "true"}]}
JSON
echo 'demo==1.0' > requirements.txt
git add .; git commit -qm "#1: base"
echo x > x; git add x; git commit -qm "#2: change"

# A pip and an osv-scanner that each report one finding.
cat > "$T/bin/pip" <<'STUB'
#!/bin/bash
echo '[{"name": "demo", "version": "1.0", "latest_version": "2.0"}]'
STUB
cat > "$T/bin/osv-scanner" <<'STUB'
#!/bin/bash
echo '{"results": [{"packages": [{"package": {"name": "demo", "version": "1.0", "ecosystem": "PyPI"},
  "vulnerabilities": [{"id": "GHSA-aaaa-bbbb-cccc", "summary": "s"}]}]}]}'
STUB
chmod +x "$T/bin/pip" "$T/bin/osv-scanner"
export PATH="$T/bin:$PATH"

# Stand-ins for what the programs import. Each records that it was loaded, then fails.
# `sys` is built in, and Python has loaded `os` before a program starts.
for m in json re datetime glob; do
  printf 'open(%s, "a").write("%s\\n")\nraise ImportError("stand-in %s")\n' \
    "__import__('posix').environ[b'IMPORTED'].decode()" "$m" "$m" > "$m.py"
done

check() {  # <name> <expected> <actual>
  if [ "$3" = "$2" ]; then ok "$1: right answer"; else bad "$1: expected '$2', got '$3'"; fi
  if [ -e "$IMPORTED" ]; then bad "$1: loaded the repository's $(sort -u "$IMPORTED" | paste -sd' ' -)"; rm -f "$IMPORTED"
  else ok "$1: no stand-in loaded"; fi
}

# The stand-ins work: without -I, Python does load them.
python3 -c 'import json' 2>/dev/null
if [ -e "$IMPORTED" ]; then ok "control: a plain python3 -c loads the stand-in"; rm -f "$IMPORTED"
else bad "control: the stand-in was not loaded, so this test proves nothing"; fi

check "revert-rate.sh" 2 "$(bash "$S/revert-rate.sh" --json 2>/dev/null | sed -n 's/.*"landed": *\([0-9]*\).*/\1/p')"

printf '{"ts": "%s", "event": "flaky", "repo": "r", "test": "t_one", "issue": 7}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$T/events.jsonl"
check "flaky-report.sh" t_one \
  "$(AUTOCODER_MERGE_EVENTS="$T/events.jsonl" bash "$S/flaky-report.sh" --json 2>/dev/null | grep -o 't_one' | head -1)"

check "retro-scope.sh events" 1 \
  "$(bash "$S/retro-scope.sh" events --issues 7 --any-repo "$T/events.jsonl" 2>/dev/null | grep -c t_one)"

printf '# Log\n\n## now - fixed #7\nseven\n\n---\n\n## now - fixed #8\neight\n' > "$T/history.md"
check "retro-scope.sh history" "seven" \
  "$(bash "$S/retro-scope.sh" history --issues 7 "$T/history.md" 2>/dev/null | grep -E '^(seven|eight)$')"

# With its settings unread, the breaker exits 2 instead of 1 (off).
bash "$S/revert-breaker.sh" --active >/dev/null 2>&1
check "revert-breaker.sh" 1 "$?"

# The last commit is selected as "security" only because the settings name its path.
check "spot-check-select.sh" security \
  "$(bash "$S/spot-check-select.sh" --issue 2 --sha "$(git rev-parse HEAD)" --labels bug 2>/dev/null)"

check "promote.sh" staging "$(bash "$S/promote.sh" --list 2>/dev/null | grep -o staging | head -1)"

# With no origin the dry run is refused, but only after the settings gave it the branch.
check "deploy.sh" "deploy.sh: refusing: cannot fetch origin/env/staging" \
  "$(bash "$S/deploy.sh" --env staging --dry-run 2>&1 | tail -1)"

check "dependency-currency.sh" outdated:pypi:demo:major \
  "$(bash "$S/dependency-currency.sh" 2>/dev/null | grep -o 'outdated:pypi:demo:major' | head -1)"

check "security-scan.sh" GHSA-aaaa-bbbb-cccc \
  "$(bash "$S/security-scan.sh" --sources osv-scanner 2>/dev/null | grep -o 'GHSA-aaaa-bbbb-cccc' | head -1)"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
