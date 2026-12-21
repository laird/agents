#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"
# The merge, landing and release scripts run their inline Python with -I (#674), so a
# json.py (or os.py, hashlib.py, ...) in the repository being worked on is never loaded
# in place of the standard library one. Each case runs a script's real code from a
# repository full of such stand-ins, and checks its answer as well as the absence of
# an import: several callers fall back to a default when their Python fails.
#
# bounce-resume.sh is not here: it sources the issue layer, whose own calls #670's other
# sub-tasks convert. test_merge_bounce.sh covers its branch_policy import.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$ROOT/plugins/autocoder/scripts"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export IMPORTED="$T/imported"
REPO="$T/repo"; mkdir -p "$REPO"; cd "$REPO" || exit 1
git init -q -b main .
git config user.email t@example.com; git config user.name t
cat > .autocoder.json <<'JSON'
{"issueSource": "file", "conflictResolver": "r1", "risk": {"high": ["danger/**"]},
 "reviewFit": {"maxChangedLines": 1, "maxFiles": 99}}
JSON
git add .autocoder.json; git commit -qm base; git branch base
mkdir danger; printf 'a\nb\nc\n' > danger/x; git add danger; git commit -qm change

# Stand-ins for what the programs import. Each records that it was loaded, then fails.
# `sys` and `time` are built in and cannot be replaced.
for m in json re subprocess datetime hashlib; do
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

check "landing-mode.sh" pr "$(bash "$S/landing-mode.sh" --mode merge --base base 2>/dev/null)"

check "render-review-digest.sh" yes \
  "$(bash "$S/render-review-digest.sh" --size-only --base base 2>/dev/null | sed -n 's/.*over=\([a-z]*\).*/\1/p')"

check "merge-conflict-fns.sh" r1 \
  "$(bash -c 'source "$1"; _cf_config "$PWD" conflictResolver' _ "$S/merge-conflict-fns.sh" 2>/dev/null)"

EV="$T/events.jsonl"
AUTOCODER_MERGE_EVENTS="$EV" bash -c 'source "$1"; merge_event issue=7' _ "$S/merge-events-lib.sh"
check "merge-events-lib.sh" 1 "$(grep -c '"issue"' "$EV" 2>/dev/null)"

# repo-id-fns.sh uses Python only where neither sha1sum nor shasum exists.
mkdir "$T/bin"; for c in bash python3 cat cut git; do ln -s "$(command -v "$c")" "$T/bin/$c"; done
check "repo-id-fns.sh" "$(printf x | python3 -I -c 'import hashlib,sys; print(hashlib.sha1(sys.stdin.buffer.read()).hexdigest())')" \
  "$(printf x | PATH="$T/bin" bash -c 'source "$1"; _autocoder_sha1' _ "$S/repo-id-fns.sh" 2>/dev/null | cut -d' ' -f1)"

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
