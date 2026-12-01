#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_security_scan.sh — security-scan.sh (#485) maps GitHub alerts and ecosystem
# scanner output to finding JSON lines with stable keys and normalised severities, merges
# one advisory reported by two sources into one line, never prints a secret's value, and
# degrades to a skip line on stderr (exit 0) when a tool, a permission or a manifest is
# missing.
# Hermetic: every external tool (gh, npm, pnpm, cargo, pip-audit, govulncheck,
# osv-scanner) is a stub on PATH that serves a fixture; nothing reaches the network.

PASS=0; FAIL=0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCAN="$ROOT/plugins/autocoder/scripts/security-scan.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FIX="$TMP/fixtures"; STUB="$TMP/bin"; LOG="$TMP/calls.log"
mkdir -p "$FIX" "$STUB"
: > "$LOG"

# A PATH with only what the script itself needs, so "not installed" is testable even on
# a host that has gh or a scanner.
BASE="$TMP/base"; mkdir -p "$BASE"
for t in bash sh git python3 sed grep head cut tr mktemp rm ls cat sort timeout gtimeout dirname env; do
  p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$BASE/$t"
done

# ── fixtures ─────────────────────────────────────────────────────────────────
# Dependabot: two pages, as gh --paginate prints them (two arrays back to back).
cat > "$FIX/dependabot.json" <<'EOF'
[{"number":7,"html_url":"https://example.test/a/7",
  "security_advisory":{"ghsa_id":"GHSA-aaaa-bbbb-cccc","summary":"Prototype pollution","severity":"high",
                       "identifiers":[{"type":"GHSA","value":"GHSA-aaaa-bbbb-cccc"},{"type":"CVE","value":"CVE-2026-0001"}]},
  "security_vulnerability":{"package":{"ecosystem":"npm","name":"lodash"},"severity":"high",
                            "vulnerable_version_range":"< 4.17.21","first_patched_version":{"identifier":"4.17.21"}},
  "dependency":{"manifest_path":"package-lock.json"}}]
[{"number":9,"html_url":"https://example.test/a/9",
  "security_advisory":{"ghsa_id":"GHSA-dddd-eeee-ffff","summary":"ReDoS","severity":"moderate"},
  "security_vulnerability":{"package":{"ecosystem":"pip","name":"urllib3"},"severity":"moderate",
                            "vulnerable_version_range":"< 2.0.7","first_patched_version":null},
  "dependency":{"manifest_path":"requirements.txt"}}]
EOF
cat > "$FIX/code-scanning.json" <<'EOF'
[{"number":3,"html_url":"https://example.test/cs/3","tool":{"name":"CodeQL"},
  "rule":{"id":"js/sql-injection","severity":"error","security_severity_level":"critical","description":"SQL injection"},
  "most_recent_instance":{"location":{"path":"src/db.js","start_line":42}}},
 {"number":4,"html_url":"https://example.test/cs/4","tool":{"name":"CodeQL"},
  "rule":{"id":"js/unused","severity":"note","description":"Unused variable"},
  "most_recent_instance":{"location":{"path":"src/x.js"}}}]
EOF
cat > "$FIX/secret-scanning.json" <<'EOF'
[{"number":1,"html_url":"https://example.test/ss/1","secret_type":"github_personal_access_token",
  "secret_type_display_name":"GitHub Personal Access Token","secret":"ghp_DO_NOT_LEAK_0123456789"}]
EOF
# npm 7+: the same GHSA as Dependabot's lodash alert, at critical, plus a string `via`.
cat > "$FIX/npm.json" <<'EOF'
{"auditReportVersion":2,"vulnerabilities":{
  "lodash":{"name":"lodash","severity":"critical","range":"<4.17.21",
            "fixAvailable":{"name":"lodash","version":"4.17.21","isSemVerMajor":false},
            "via":[{"source":1001,"name":"lodash","title":"Prototype pollution",
                    "url":"https://github.com/advisories/GHSA-aaaa-bbbb-cccc","severity":"critical","range":"<4.17.21"}]},
  "wrapper":{"name":"wrapper","severity":"critical","range":"*","fixAvailable":true,"via":["lodash"]}}}
EOF
# npm 6 / pnpm: an advisories map.
cat > "$FIX/pnpm.json" <<'EOF'
{"advisories":{"1500":{"module_name":"minimist","severity":"moderate","title":"Prototype pollution in minimist",
  "url":"https://github.com/advisories/GHSA-xvch-5gv4-984h","github_advisory_id":"GHSA-xvch-5gv4-984h",
  "patched_versions":">=1.2.6","vulnerable_versions":"<1.2.6","findings":[{"version":"1.2.5","paths":["a>minimist"]}]}}}
EOF
cat > "$FIX/cargo.json" <<'EOF'
{"vulnerabilities":{"found":true,"count":1,"list":[
  {"advisory":{"id":"RUSTSEC-2026-0005","package":"smallvec","title":"Buffer overflow","url":"","aliases":["CVE-2026-0005"],
               "cvss":"CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"},
   "versions":{"patched":[">=1.6.1"]},"package":{"name":"smallvec","version":"1.6.0"}}]}}
EOF
cat > "$FIX/pip-a.json" <<'EOF'
{"dependencies":[{"name":"jinja2","version":"3.1.2","vulns":[{"id":"PYSEC-2026-1","fix_versions":["3.1.3"],
  "aliases":["GHSA-h5c8-rqwp-cp95"],"description":"Template injection\nmore text"}]},
 {"name":"six","version":"1.16.0","vulns":[]}]}
EOF
cat > "$FIX/pip-b.json" <<'EOF'
[{"name":"pyyaml","version":"5.3","vulns":[{"id":"PYSEC-2020-96","fix_versions":["5.4"],"aliases":[],"description":"Arbitrary code execution"}]}]
EOF
# govulncheck streams pretty-printed objects, not JSON lines.
cat > "$FIX/govulncheck.json" <<'EOF'
{
  "config": {"protocol_version": "v1.0.0"}
}
{
  "osv": {"id": "GO-2026-0100", "summary": "Request smuggling in x/net", "aliases": ["CVE-2026-0100"]}
}
{
  "finding": {"osv": "GO-2026-0100", "fixed_version": "v0.23.0",
              "trace": [{"module": "golang.org/x/net", "version": "v0.20.0", "package": "golang.org/x/net/http2"}]}
}
{
  "finding": {"osv": "GO-2026-0100", "fixed_version": "v0.23.0",
              "trace": [{"module": "golang.org/x/net", "version": "v0.20.0", "package": "golang.org/x/net/http2", "function": "Serve"}]}
}
{
  "osv": {"id": "GO-2026-0200", "summary": "Panic in x/text", "aliases": []}
}
{
  "finding": {"osv": "GO-2026-0200", "fixed_version": "v0.14.0",
              "trace": [{"module": "golang.org/x/text", "version": "v0.13.0"}]}
}
{
  "osv": {"id": "GO-2026-0300", "summary": "DoS in x/crypto", "aliases": []}
}
{
  "finding": {"osv": "GO-2026-0300", "fixed_version": "v0.17.0",
              "trace": [{"module": "golang.org/x/crypto", "version": "v0.16.0", "package": "golang.org/x/crypto/ssh"}]}
}
EOF
# What a module-level scan (-scan=module) reports: the config names the level, and every
# finding's trace stops at the module.
cat > "$FIX/govulncheck-module.json" <<'EOF'
{"config": {"protocol_version": "v1.0.0", "scan_level": "module"}}
{"osv": {"id": "GO-2026-0100", "summary": "Request smuggling in x/net", "aliases": ["CVE-2026-0100"]}}
{"finding": {"osv": "GO-2026-0100", "fixed_version": "v0.23.0",
             "trace": [{"module": "golang.org/x/net", "version": "v0.20.0"}]}}
EOF
cat > "$FIX/osv.json" <<'EOF'
{"results":[{"source":{"path":"/repo/go.sum","type":"lockfile"},"packages":[
  {"package":{"name":"golang.org/x/net","version":"v0.20.0","ecosystem":"Go"},
   "vulnerabilities":[{"id":"GO-2026-0100","summary":"Request smuggling in x/net","aliases":["CVE-2026-0100"]}],
   "groups":[{"ids":["GO-2026-0100"],"max_severity":"7.5"}]}]}]}
EOF

# ── stubs ────────────────────────────────────────────────────────────────────
# Each stub logs its arguments and serves the fixture; $FAIL_<tool> makes it fail.
cat > "$STUB/gh" <<EOF
#!/bin/bash
echo "gh \$*" >> "$LOG"
case "\$*" in
  *dependabot/alerts*)      [ -n "\${FAIL_DEPENDABOT:-}" ] && { echo "HTTP 403: Resource not accessible by integration (https://api.github.com/)" >&2; exit 1; }; cat "$FIX/dependabot.json" ;;
  *code-scanning/alerts*)   [ -n "\${FAIL_CODESCAN:-}" ] && { echo "HTTP 404: Advanced Security must be enabled for this repository" >&2; exit 1; }; cat "$FIX/code-scanning.json" ;;
  *secret-scanning/alerts*) cat "$FIX/secret-scanning.json" ;;
  *) exit 1 ;;
esac
EOF
cat > "$STUB/npm" <<EOF
#!/bin/bash
echo "npm \$*" >> "$LOG"
[ -n "\${NPM_ERROR:-}" ] && { echo '{"error":{"code":"E401","summary":"Unable to authenticate, need: Basic realm"}}'; exit 1; }
[ -n "\${NPM_CREDERR:-}" ] && { echo '{"error":{"code":"E403","summary":"403 Forbidden - GET https://bob:hunter2@reg.example.test/-/npm/v1/security/audits"}}'; exit 1; }
[ -n "\${NPM_CREDERR_OTHER:-}" ] && { echo '{"error":{"code":"E401","summary":"GET as npmuser:NPMBARE@reg.example.test with Bearer NPMBEARER and --token=NPMFLAG, Basic NPMBASIC, Authorization: token NPMGHTOKEN, --password '"'"'NPM QUOTED'"'"', api_key=NPMKEY, Token: NPMCAPTOKEN"}}'; exit 1; }
[ -n "\${NPM_CREDERR_SHAPES:-}" ] && { echo '{"error":{"code":"E403","summary":"403 Forbidden - GET https://ci:pa/ss-NPMSLASH@reg.example.test/x and https://ci:pa@ss-NPMAT@reg.example.test/y"}}'; exit 1; }
[ -n "\${NPM_CREDERR_SPACE:-}" ] && { printf '{"error":{"code":"E401","summary":"%0170d GET https://ci:pass word-NPMSPACE@reg.example.test/x"}}\n' 0; exit 1; }
[ -n "\${NPM_BLANK:-}" ] && { printf '\\n  \\n'; exit 0; }
[ -n "\${NPM_ODD:-}" ] && { echo '{"auditReportVersion":3,"something":{}}'; exit 0; }
cat "$FIX/npm.json"; exit 1
EOF
cat > "$STUB/pnpm" <<EOF
#!/bin/bash
echo "pnpm \$*" >> "$LOG"; cat "$FIX/pnpm.json"; exit 1
EOF
cat > "$STUB/cargo" <<EOF
#!/bin/bash
echo "cargo \$*" >> "$LOG"
[ "\$2" = "--version" ] && { echo "cargo-audit 0.20.0"; exit 0; }
cat "$FIX/cargo.json"; exit 1
EOF
cat > "$STUB/pip-audit" <<EOF
#!/bin/bash
echo "pip-audit \$*" >> "$LOG"
# Model pip-audit 2.10 without resolution (--disable-pip), with its real messages: an unpinned
# requirement fails the file; a URL or editable one is audited around and named in skip_reason.
req=""; prev=""; for a in "\$@"; do [ "\$prev" = "-r" ] && req="\$a"; prev="\$a"; done
case " \$* " in *" --disable-pip "*)
  if grep -q '@ ' "\$req" 2>/dev/null; then
    echo '{"dependencies":[{"name":"six","version":"1.16.0","vulns":[]},{"name":"mypkg","skip_reason":"URL requirements cannot be pinned to a specific package version"}]}'; exit 0
  elif grep -q '^-e' "\$req" 2>/dev/null; then
    echo '{"dependencies":[{"name":"six","version":"1.16.0","vulns":[]},{"name":"localpkg","skip_reason":"could not deduce package version from URL requirement"}]}'; exit 0
  elif grep -q '>=' "\$req" 2>/dev/null; then
    echo "WARNING:pip_audit._cli:--no-deps is supported, but users are encouraged to fully hash their pinned dependencies" >&2
    echo "ERROR:pip_audit._cli:requirement requests is not pinned to an exact version: requests>=2" >&2; exit 1
  fi ;;
esac
case "\$*" in *"requirements dev.txt"*) cat "$FIX/pip-b.json" ;; *requirements.txt*) cat "$FIX/pip-a.json" ;; *requirements-dev.txt*) cat "$FIX/pip-b.json" ;; esac
exit 1
EOF
cat > "$STUB/govulncheck" <<EOF
#!/bin/bash
echo "govulncheck \$*" >> "$LOG"; echo "GOTOOLCHAIN=\${GOTOOLCHAIN:-unset}" >> "$LOG"
[ -n "\${GOVULN_MODULE:-}" ] && { cat "$FIX/govulncheck-module.json"; exit 3; }
cat "$FIX/govulncheck.json"; exit 3
EOF
cat > "$STUB/osv-scanner" <<EOF
#!/bin/bash
echo "osv-scanner \$*" >> "$LOG"
[ -n "\${OSV_GARBAGE:-}" ] && { echo "Scanning... not json"; exit 1; }
[ -n "\${OSV_EMPTY:-}" ] && { echo "No package sources found, --help for usage information." >&2; exit 128; }
[ -n "\${OSV_NULL:-}" ] && { echo '{"results": null}'; exit 0; }
[ -n "\${OSV_ODD:-}" ] && { echo '{"results": {}}'; exit 0; }
[ -n "\${OSV_CRED:-}" ] && { echo "fetching https://alice:s3cr3tT0ken@registry.example.test/x failed" >&2; exit 1; }
[ -n "\${OSV_CRED_SLASH:-}" ] && { echo "fetching https://ci:pa/ss-SLASHTAIL@reg.example.test/x failed" >&2; exit 1; }
[ -n "\${OSV_CRED_AT:-}" ] && { echo "fetching https://ci:pa@ss-ATTAIL@reg.example.test/x failed" >&2; exit 1; }
[ -n "\${OSV_CRED_BARE:-}" ] && { echo "fetching ci:BARETOKEN@reg.example.test failed" >&2; exit 1; }
[ -n "\${OSV_CRED_BEARER:-}" ] && { echo "401 with Authorization: Bearer BEARERTOKEN.x-y" >&2; exit 1; }
[ -n "\${OSV_CRED_GHTOKEN:-}" ] && { echo "sent Authorization: token GHTOKENVALUE" >&2; exit 1; }
[ -n "\${OSV_CRED_QUOTED:-}" ] && { echo "ran with --password \\"QUOTED PASS\\" and BEARER UPPERBEARER" >&2; exit 1; }
[ -n "\${OSV_CRED_KEY:-}" ] && { echo "config password=KEYPASS token: KEYTOKEN Password: CAPPASS Secret=CAPSECRET" >&2; exit 1; }
[ -n "\${OSV_CRED_FLAG:-}" ] && { echo "ran with --password=FLAGPASS --token FLAGTOKEN" >&2; exit 1; }
[ -n "\${OSV_CRED_SPACE:-}" ] && { printf '%0170d https://ci:pass word-SPACETAIL@reg.example.test/x failed\n' 0 >&2; exit 1; }
[ -n "\${OSV_CRED_LONG:-}" ] && { printf '%0175d https://ci:LONGTAILSECRET@reg.example.test/x failed\n' 0 >&2; exit 1; }
cat "$FIX/osv.json"; exit 1
EOF
chmod +x "$STUB"/*

# A repo with every manifest and a GitHub origin (fetched from nowhere: the URL is never used).
mkrepo() {  # <dir> <origin url>
  mkdir -p "$1"
  git -C "$1" init -q
  git -C "$1" remote add origin "$2"
}
R="$TMP/repo"; mkrepo "$R" "git@github.com:acme/widget.git"
for f in package-lock.json pnpm-lock.yaml Cargo.lock requirements.txt requirements-dev.txt go.mod; do : > "$R/$f"; done

run() {  # <repo> [args...]: stdout to $OUT, stderr to $ERR, rc to $RC
  local repo="$1"; shift
  ( cd "$repo" && PATH="$STUB:$BASE" bash "$SCAN" "$@" ) > "$TMP/out" 2> "$TMP/err"
  RC=$?; OUT=$(cat "$TMP/out"); ERR=$(cat "$TMP/err")
}
line_for() { printf '%s\n' "$OUT" | python3 -c "
import json,sys
for l in sys.stdin:
    l=l.strip()
    if l and json.loads(l)['key']==sys.argv[1]: print(l)" "$1"; }
field() { python3 -c "import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print('' if v is None else v)" "$1" "$2"; }

# ── 1. everything available ──────────────────────────────────────────────────
run "$R"
check "exits 0 with every source available" '[ "$RC" -eq 0 ]'
check "every stdout line is a JSON object with the full schema" 'printf "%s\n" "$OUT" | python3 -c "
import json,sys
need={\"key\",\"source\",\"kind\",\"severity\",\"package\",\"current\",\"fixed\",\"update\",\"title\",\"url\",\"detail\"}
n=0
for l in sys.stdin:
    l=l.strip()
    if not l: continue
    d=json.loads(l); n+=1
    assert set(d)==need, d
    assert d[\"kind\"]==\"security\" and d[\"update\"] is None
    assert d[\"severity\"] in (\"critical\",\"high\",\"medium\",\"low\")
assert n>0
"'
check "output is sorted by key" '[ "$(printf "%s\n" "$OUT" | python3 -c "import json,sys; print(\"\n\".join(json.loads(l)[\"key\"] for l in sys.stdin if l.strip()))")" = "$(printf "%s\n" "$OUT" | python3 -c "import json,sys; print(\"\n\".join(sorted(json.loads(l)[\"key\"] for l in sys.stdin if l.strip())))")" ]'

L=$(line_for "vuln:npm:lodash:GHSA-aaaa-bbbb-cccc")
check "Dependabot and npm audit on one GHSA merge into one line" '[ -n "$L" ] && [ "$(printf "%s\n" "$OUT" | grep -c "lodash")" -eq 1 ]'
check "the merged line lists both sources" '[ "$(field "$L" source)" = "dependabot,npm-audit" ]'
check "the merged line takes the higher severity (critical over high)" '[ "$(field "$L" severity)" = "critical" ]'
check "the merged line keeps the fixed version" '[ "$(field "$L" fixed)" = "4.17.21" ]'
check "a string via (a transitive path) adds no finding" '! printf "%s\n" "$OUT" | grep -q "\"package\": \"wrapper\""'

L=$(line_for "vuln:pypi:urllib3:GHSA-dddd-eeee-ffff")
check "second Dependabot page is read; pip ecosystem is pypi; moderate is medium" '[ -n "$L" ] && [ "$(field "$L" severity)" = "medium" ]'

L=$(line_for "code-scanning:3")
check "code scanning: security_severity_level wins (critical)" '[ "$(field "$L" severity)" = "critical" ]'
check "code scanning: title names the rule and location" 'case "$(field "$L" title)" in *"SQL injection"*"src/db.js:42"*) true ;; *) false ;; esac'
L=$(line_for "code-scanning:4")
check "code scanning: rule severity note maps to low" '[ "$(field "$L" severity)" = "low" ]'

L=$(line_for "secret-scanning:1")
check "secret scanning: critical, named by type" '[ "$(field "$L" severity)" = "critical" ] && case "$(field "$L" title)" in *"GitHub Personal Access Token"*) true ;; *) false ;; esac'
check "secret scanning: the secret value is never printed" '! printf "%s%s" "$OUT" "$ERR" | grep -q "ghp_DO_NOT_LEAK"'

L=$(line_for "vuln:npm:minimist:GHSA-xvch-5gv4-984h")
check "pnpm advisories format: current version and patched range" '[ "$(field "$L" current)" = "1.2.5" ] && [ "$(field "$L" fixed)" = ">=1.2.6" ]'
check "pnpm advisories format: source is pnpm-audit" '[ "$(field "$L" source)" = "pnpm-audit" ]'

L=$(line_for "vuln:cargo:smallvec:RUSTSEC-2026-0005")
check "cargo audit: RUSTSEC id, current and patched versions" '[ "$(field "$L" current)" = "1.6.0" ] && [ "$(field "$L" fixed)" = ">=1.6.1" ]'
check "cargo audit: a CVSS vector is not mistaken for a score (medium)" '[ "$(field "$L" severity)" = "medium" ]'

L=$(line_for "vuln:pypi:jinja2:GHSA-h5c8-rqwp-cp95")
check "pip-audit: keyed by the GHSA alias; title is the first description line" '[ -n "$L" ] && case "$(field "$L" title)" in *"Template injection ("*) true ;; *) false ;; esac'
check "pip-audit: every requirements file is audited" '[ -n "$(line_for "vuln:pypi:pyyaml:PYSEC-2020-96")" ] && [ "$(grep -c "^pip-audit" "$LOG")" -eq 2 ]'
check "pip-audit: a dependency with no vulns adds nothing" '! printf "%s\n" "$OUT" | grep -q "\"six\""'
check "pip-audit: by default never resolves or builds (--no-deps --disable-pip on every call) (#509)" '[ "$(grep "^pip-audit" "$LOG" | grep -c -- "--no-deps --disable-pip")" -eq "$(grep -c "^pip-audit" "$LOG")" ] && [ "$(grep -c "^pip-audit" "$LOG")" -ge 1 ]'

L=$(line_for "vuln:go:golang.org/x/net:GO-2026-0100")
check "govulncheck stream: one finding per advisory and module, reachable means high" '[ -n "$L" ] && [ "$(printf "%s\n" "$OUT" | grep -c "GO-2026-0100")" -eq 1 ] && [ "$(field "$L" severity)" = "high" ]'
check "osv-scanner on the same advisory merges with govulncheck" '[ "$(field "$L" source)" = "govulncheck,osv-scanner" ]'
check "govulncheck: a called symbol says so" 'case "$(field "$L" detail)" in *"called from this module"*) true ;; *) false ;; esac'
L=$(line_for "vuln:go:golang.org/x/text:GO-2026-0200")
check "govulncheck: a module that is only required is low, not reachable" '[ "$(field "$L" severity)" = "low" ] && case "$(field "$L" detail)" in *"required but not imported"*) true ;; *) false ;; esac'
L=$(line_for "vuln:go:golang.org/x/crypto:GO-2026-0300")
check "govulncheck: a package imported but not called is medium" '[ "$(field "$L" severity)" = "medium" ] && case "$(field "$L" detail)" in *"imported but not called"*) true ;; *) false ;; esac'
check "secret scanning asks the API to hide the secret value" 'grep -q "secret-scanning/alerts?state=open&per_page=100&hide_secret=true" "$LOG"'

check "GitHub sources use the repo parsed from origin" 'grep -q "gh api --paginate repos/acme/widget/dependabot/alerts?state=open&per_page=100" "$LOG"'
check "no skip lines when every source is available" '! printf "%s" "$ERR" | grep -q "autocoder-security: skip"'

FIRST="$OUT"; run "$R"
check "a second run prints the same lines (stable keys and order)" '[ "$OUT" = "$FIRST" ]'

# ── 2. API permission errors ─────────────────────────────────────────────────
: > "$LOG"
FAIL_DEPENDABOT=1 FAIL_CODESCAN=1 run "$R"
check "a 403 and a 404 still exit 0" '[ "$RC" -eq 0 ]'
check "a 403 is a skip line with gh's reason" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip dependabot: HTTP 403: Resource not accessible"'
check "a 404 is a skip line with gh's reason" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip code-scanning: HTTP 404"'
check "the other sources still report" '[ -n "$(line_for "secret-scanning:1")" ] && [ -n "$(line_for "vuln:npm:lodash:GHSA-aaaa-bbbb-cccc")" ]'
check "a failed source contributes no lines" '[ -z "$(line_for "code-scanning:3")" ]'

# ── 3. non-GitHub remote, no manifests ───────────────────────────────────────
R2="$TMP/plain"; mkrepo "$R2" "https://gitlab.example/acme/widget.git"
: > "$LOG"
OSV_EMPTY=1 run "$R2"
check "non-GitHub remote, no manifests: exit 0, no findings" '[ "$RC" -eq 0 ] && [ -z "$(cat "$TMP/out" | grep -v "^$")" ]'
for s in dependabot code-scanning secret-scanning; do
  check "non-GitHub remote: $s is skipped as not a GitHub remote" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip $s: origin is not a GitHub remote"'
done
check "non-GitHub remote: gh is never called" '! grep -q "^gh " "$LOG"'
for pair in "npm-audit:no package-lock.json" "pnpm-audit:no pnpm-lock.yaml" "cargo-audit:no Cargo.lock" "pip-audit:no requirements" "govulncheck:no go.mod"; do
  s=${pair%%:*}; why=${pair#*:}
  check "no manifest: $s is skipped ($why)" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip $s: $why"'
done

# ── 4. tools missing ─────────────────────────────────────────────────────────
( cd "$R" && PATH="$BASE" bash "$SCAN" ) > "$TMP/out" 2> "$TMP/err"; RC=$?; ERR=$(cat "$TMP/err")
check "no tools at all: exit 0, nothing on stdout" '[ "$RC" -eq 0 ] && [ ! -s "$TMP/out" ]'
for pair in "dependabot:gh is not installed" "npm-audit:npm is not installed" "pnpm-audit:pnpm is not installed" "cargo-audit:cargo is not installed" "pip-audit:pip-audit is not installed" "govulncheck:govulncheck is not installed" "osv-scanner:osv-scanner is not installed"; do
  s=${pair%%:*}; why=${pair#*:}
  check "missing tool: $s says $why" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip $s: $why"'
done
# cargo present, the cargo-audit subcommand not.
NOAUDIT="$TMP/noaudit"; mkdir -p "$NOAUDIT"
printf '#!/bin/bash\nexit 101\n' > "$NOAUDIT/cargo"; chmod +x "$NOAUDIT/cargo"
( cd "$R" && PATH="$NOAUDIT:$BASE" bash "$SCAN" --sources cargo-audit ) > /dev/null 2> "$TMP/err"
check "cargo without the audit subcommand: skipped as cargo-audit not installed" 'grep -q "^autocoder-security: skip cargo-audit: cargo-audit is not installed" "$TMP/err"'

# ── 5. bad scanner output ────────────────────────────────────────────────────
OSV_GARBAGE=1 run "$R" --sources osv-scanner
check "output that is not JSON: skipped, exit 0" '[ "$RC" -eq 0 ] && [ -z "$OUT" ] && printf "%s" "$ERR" | grep -q "^autocoder-security: skip osv-scanner: output is not JSON"'
OSV_EMPTY=1 run "$R" --sources osv-scanner
check "no output: skipped with the scanner's stderr as the reason" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip osv-scanner: No package sources found"'

NPM_ERROR=1 run "$R" --sources npm-audit
check "an npm --json error object is a skip with its code, not a clean scan" '[ "$RC" -eq 0 ] && [ -z "$OUT" ] && printf "%s" "$ERR" | grep -q "^autocoder-security: skip npm-audit: E401 Unable to authenticate"'
NPM_CREDERR=1 run "$R" --sources npm-audit
check "credentials in an npm error summary are redacted too" '! printf "%s" "$ERR" | grep -q "hunter2" && printf "%s" "$ERR" | grep -q "https://\\*\\*\\*@reg.example.test"'
NPM_BLANK=1 run "$R" --sources npm-audit
check "whitespace-only output is a skip, not a clean scan" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip npm-audit: no output"'
NPM_ODD=1 run "$R" --sources npm-audit
check "an audit report of an unknown shape is a skip, not a clean scan" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip npm-audit: no audit report"'
OSV_NULL=1 run "$R" --sources osv-scanner
check "osv-scanner results null is a clean scan: no findings, no skip" '[ "$RC" -eq 0 ] && [ -z "$OUT" ] && ! printf "%s" "$ERR" | grep -q skip'
OSV_ODD=1 run "$R" --sources osv-scanner
check "osv-scanner results of another type is a skip, not a clean scan" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip osv-scanner: no scan report"'
OSV_CRED=1 run "$R" --sources osv-scanner
check "credentials in a URL are redacted from a skip reason" 'printf "%s" "$ERR" | grep -q "https://\*\*\*@registry.example.test" && ! printf "%s" "$ERR" | grep -q "s3cr3tT0ken"'
# #497: a password holding / or @ is masked whole, and the mask runs before the 200-char cut.
OSV_CRED_SLASH=1 run "$R" --sources osv-scanner
check "a / in a URL password is redacted" 'printf "%s" "$ERR" | grep -q "https://\*\*\*@reg.example.test" && ! printf "%s" "$ERR" | grep -q "SLASHTAIL"'
OSV_CRED_AT=1 run "$R" --sources osv-scanner
check "an @ in a URL password is redacted, tail included" 'printf "%s" "$ERR" | grep -q "https://\*\*\*@reg.example.test" && ! printf "%s" "$ERR" | grep -q "ATTAIL"'
OSV_CRED_LONG=1 run "$R" --sources osv-scanner
check "credentials are masked before the reason is cut to 200 chars" '! printf "%s" "$ERR" | grep -q "LONGTAIL" && printf "%s" "$ERR" | grep -q "https://\\*\\*\\*@"'
# #501: credentials outside a URL, on the shell path (reason_from) and the Python path (skip()).
OSV_CRED_BARE=1 run "$R" --sources osv-scanner
check "user:token@host without a scheme is redacted" 'printf "%s" "$ERR" | grep -q "\*\*\*@reg.example.test" && ! printf "%s" "$ERR" | grep -q "BARETOKEN"'
OSV_CRED_BEARER=1 run "$R" --sources osv-scanner
check "a Bearer token is redacted" 'printf "%s" "$ERR" | grep -q "Bearer \*\*\*" && ! printf "%s" "$ERR" | grep -q "BEARERTOKEN"'
OSV_CRED_GHTOKEN=1 run "$R" --sources osv-scanner
check "an Authorization: token header is redacted" 'printf "%s" "$ERR" | grep -q "token \*\*\*" && ! printf "%s" "$ERR" | grep -q "GHTOKENVALUE"'
OSV_CRED_FLAG=1 run "$R" --sources osv-scanner
check "--password= and --token values are redacted" 'printf "%s" "$ERR" | grep -q -- "--password=\*\*\* --token \*\*\*" && ! printf "%s" "$ERR" | grep -qE "FLAGPASS|FLAGTOKEN"'
OSV_CRED_QUOTED=1 run "$R" --sources osv-scanner
check "a quoted flag value and an upper-case BEARER are redacted" '! printf "%s" "$ERR" | grep -qE "QUOTED|UPPERBEARER" && printf "%s" "$ERR" | grep -q -- "--password \*\*\*"'
OSV_CRED_KEY=1 run "$R" --sources osv-scanner
check "password=, token:, Password: and Secret= values are redacted" '! printf "%s" "$ERR" | grep -qE "KEYPASS|KEYTOKEN|CAPPASS|CAPSECRET" && printf "%s" "$ERR" | grep -q "password=\*\*\* token: \*\*\*"'
NPM_CREDERR_OTHER=1 run "$R" --sources npm-audit
check "npm error summary (Python path): every #501 shape is redacted" '! printf "%s" "$ERR" | grep -qE "NPMBARE|NPMBEARER|NPMFLAG|NPMBASIC|NPMGHTOKEN|NPM QUOTED|NPMKEY|NPMCAPTOKEN" && printf "%s" "$ERR" | grep -q "^autocoder-security: skip npm-audit: E401"'
# #500: a space in a URL password does not split the mask, and the mask runs before the cut (the secret
# straddles the 200-char cut, so a mask that ran after it would leave a prefix behind).
OSV_CRED_SPACE=1 run "$R" --sources osv-scanner
check "a space in a URL password is masked whole, before the cut" '! printf "%s" "$ERR" | grep -qE "pass|SPACETAIL" && printf "%s" "$ERR" | grep -q "https://\*\*\*@"'
NPM_CREDERR_SPACE=1 run "$R" --sources npm-audit
check "npm error summary: a space in a URL password is masked whole, before the cut" '! printf "%s" "$ERR" | grep -qE "pass|NPMSPACE" && printf "%s" "$ERR" | grep -q "https://\*\*\*@"'
NPM_CREDERR_SHAPES=1 run "$R" --sources npm-audit
check "npm error summary: / and @ in URL passwords are redacted" '! printf "%s" "$ERR" | grep -qE "NPMSLASH|NPMAT" && printf "%s" "$ERR" | grep -q "https://\*\*\*@reg.example.test"'
R3="$TMP/spaced"; mkrepo "$R3" "https://gitlab.example/acme/widget.git"; : > "$R3/requirements dev.txt"
: > "$LOG"
: > "$LOG"; AUTOCODER_PIP_AUDIT_RESOLVE=1 run "$R" --sources pip-audit
check "pip-audit: AUTOCODER_PIP_AUDIT_RESOLVE=1 resolves as before (no --no-deps)" '[ "$(grep -c "^pip-audit" "$LOG")" -ge 1 ] && ! grep "^pip-audit" "$LOG" | grep -q -- "--disable-pip"'
# #509: a file that cannot be audited whole without resolution is a skip line, never a clean pass.
for case in "unpinned|requests>=2|requirements.txt: requirement requests is not pinned" "url|mypkg @ https://example.invalid/mypkg.whl|mypkg: URL requirements cannot be pinned" "editable|-e ./localpkg|localpkg: could not deduce package version" "include|-r more/prod.txt|includes another requirements file" "attached-include|-rmore.txt|includes another requirements file" "abbreviated-constraint|--cons c.txt|includes another requirements file" "attached-constraint|-cc.txt|includes another requirements file"; do
  name=${case%%|*}; rest=${case#*|}; line=${rest%%|*}; want=${rest#*|}
  Rp="$TMP/pip-$name"; mkrepo "$Rp" "https://gitlab.example/acme/widget.git"; printf 'six==1.16.0\n%s\n' "$line" > "$Rp/requirements.txt"
  : > "$LOG"; run "$Rp" --sources pip-audit
  check "pip-audit: a $name requirement is a skip line, not a clean pass (#509)" 'printf "%s" "$ERR" | grep -q "^autocoder-security: skip pip-audit: .*$want" && [ -z "$OUT" ] && ! printf "%s" "$ERR" | grep -q "ERROR:pip_audit"'
done
Rp="$TMP/pip-hashes"; mkrepo "$Rp" "https://gitlab.example/acme/widget.git"; printf -- '--require-hashes\nsix==1.16.0 --hash=sha256:abc\n' > "$Rp/requirements.txt"
: > "$LOG"; run "$Rp" --sources pip-audit
check "pip-audit: --require-hashes is not mistaken for an include (#509)" '[ "$(grep -c "^pip-audit" "$LOG")" -eq 1 ] && ! printf "%s" "$ERR" | grep -q "includes another"'
: > "$LOG"
OSV_EMPTY=1 run "$R3" --sources pip-audit
check "a requirements file name with a space is audited as one file" '[ "$(grep -c "^pip-audit" "$LOG")" -eq 1 ] && [ -n "$(line_for "vuln:pypi:pyyaml:PYSEC-2020-96")" ] && ! printf "%s" "$ERR" | grep -q skip'

# ── 6. --sources, arguments ──────────────────────────────────────────────────
: > "$LOG"
run "$R" --sources dependabot,cargo-audit
check "--sources runs only the named sources" '! grep -q "^npm\|^pnpm\|^pip-audit\|^govulncheck\|^osv-scanner\|code-scanning\|secret-scanning" "$LOG" && grep -q "dependabot/alerts" "$LOG"'
check "--sources output holds only those sources" '[ "$(printf "%s\n" "$OUT" | python3 -c "import json,sys; print(\",\".join(sorted({s for l in sys.stdin if l.strip() for s in json.loads(l)[\"source\"].split(\",\")})))")" = "cargo-audit,dependabot" ]'
run "$R" --sources nope
check "an unknown source is a usage error (exit 2)" '[ "$RC" -eq 2 ]'
run "$R" --timeout soon
check "a non-numeric --timeout is a usage error (exit 2)" '[ "$RC" -eq 2 ]'
run "$R" --bogus
check "an unknown argument is a usage error (exit 2)" '[ "$RC" -eq 2 ]'
NOTGIT="$TMP/notgit"; mkdir -p "$NOTGIT"
run "$NOTGIT"
check "outside a git checkout: exit 2" '[ "$RC" -eq 2 ]'

# ── 6b. govulncheck builds nothing unless asked (#511) ───────────────────────
: > "$LOG"
GOTOOLCHAIN=auto OSV_EMPTY=1 run "$R" --sources govulncheck
check "govulncheck by default scans the module graph only (-scan=module), no package load" 'grep -qx "govulncheck -scan=module -json ./..." "$LOG"'
check "govulncheck by default may not fetch a toolchain (GOTOOLCHAIN=local)" 'grep -qx "GOTOOLCHAIN=local" "$LOG"'
: > "$LOG"
(unset GOTOOLCHAIN; AUTOCODER_GOVULNCHECK_SYMBOL=1 OSV_EMPTY=1 run "$R" --sources govulncheck)
check "AUTOCODER_GOVULNCHECK_SYMBOL=1 restores the symbol scan" 'grep -qx "govulncheck -json ./..." "$LOG" && ! grep -q -- "-scan=module" "$LOG" && grep -qx "GOTOOLCHAIN=unset" "$LOG"'
GOVULN_MODULE=1 run "$R" --sources govulncheck
L=$(printf '%s\n' "$OUT" | grep "GO-2026-0100\|CVE-2026-0100" | head -1)
check "a module-level finding is medium, not 'required but not imported'" '[ -n "$L" ] && [ "$(field "$L" severity)" = "medium" ] && case "$(field "$L" detail)" in *"module-level scan does not check"*) true ;; *) false ;; esac'

# ── 7. read-only ─────────────────────────────────────────────────────────────
check "never touches the tracker: no issue layer, no gh write verbs" '! grep -qE "issue-fns|issue_(create|comment|update)|gh (issue|api -X|api --method)" "$SCAN"'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
