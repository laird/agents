#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_dependency_currency.sh — dependency-currency.sh maps each ecosystem's
# "outdated" output to finding lines: one grouped minor/patch finding per ecosystem
# and one finding per major, with stable keys; missing tools are skipped (#487).
# Every tool is a stub on a PATH that holds nothing else, so no real npm, cargo,
# pip or go ever runs. Nothing touches the issue layer.

PASS=0; FAIL=0
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts/dependency-currency.sh"

ok()  { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want '$2', got '$3'"; fi; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# A PATH with only what the script itself needs, so the host's real tools stay out.
BASE="$TMP/base"; mkdir -p "$BASE"
for t in python3 mktemp rm head tr cat sed wc; do
  p=$(command -v "$t") || { echo "FAIL: test needs $t"; exit 1; }
  ln -s "$p" "$BASE/$t"
done
STUBS="$TMP/stubs"; mkdir -p "$STUBS"
stub() {  # stub <name> <exit> <stdout file>: a tool that prints a fixture and logs its args
  cat > "$STUBS/$1" <<EOF
#!$(command -v bash)
echo "\$*" >> "$TMP/calls.$1"
echo "GOFLAGS=\${GOFLAGS:-}" >> "$TMP/env.$1"
[ "\$1" = --version ] && exit 0
[ "\$1 \$2" = "outdated --version" ] && exit 0
cat "$3"
exit $2
EOF
  chmod +x "$STUBS/$1"
}

# field <jsonl> <key> <field>: one field of the finding with that key ("MISSING" if none)
field() {
  python3 -c '
import json, sys
for line in open(sys.argv[1]):
    o = json.loads(line)
    if o["key"] == sys.argv[2]:
        v = o.get(sys.argv[3]); print("null" if v is None else v); break
else:
    print("MISSING")' "$1" "$2" "$3"
}
count() { grep -c . "$1" 2>/dev/null || true; }

run() {  # run <project dir> <out> <err>
  PATH="$STUBS:$BASE" "$BASH" "$SCRIPT" --dir "$1" > "$2" 2> "$3"
}

# ── fixtures ─────────────────────────────────────────────────────────────────
cat > "$TMP/npm.json" <<'EOF'
{
  "lodash":  {"current": "4.17.20", "wanted": "4.17.21", "latest": "4.17.21", "location": "node_modules/lodash"},
  "express": {"current": "4.18.2",  "wanted": "4.21.0",  "latest": "5.0.1",   "location": "node_modules/express"},
  "chalk":   {"current": "5.2.0",   "wanted": "5.3.0",   "latest": "5.3.0",   "location": "node_modules/chalk"},
  "left":    [{"current": "0.3.1", "latest": "0.4.0"}, {"current": "0.3.1", "latest": "0.4.0"}],
  "gone":    {"current": "1.0.0",   "latest": "Removed"}
}
EOF
cat > "$TMP/cargo.json" <<'EOF'
{"crate_name":"app","dependencies":[{"name":"serde","project":"1.0.150","compat":"1.0.200","latest":"1.0.200","kind":"Normal"},{"name":"tokio","project":"0.2.25","compat":"0.2.25","latest":"1.38.0","kind":"Normal"},{"name":"same","project":"2.0.0","compat":"---","latest":"2.0.0","kind":"Normal"}]}
{"crate_name":"lib","dependencies":[{"name":"serde","project":"1.0.150","compat":"1.0.200","latest":"1.0.200","kind":"Normal"}]}
EOF
cat > "$TMP/pip.json" <<'EOF'
[{"name":"requests","version":"2.28.0","latest_version":"2.32.3","latest_filetype":"wheel"},
 {"name":"Django","version":"3.2.20","latest_version":"5.0.6","latest_filetype":"wheel"},
 {"name":"zope.interface","version":"6.0","latest_version":"6.4","latest_filetype":"wheel"},
 {"name":"ansible","version":"9.0.0","latest_version":"11.0.0","latest_filetype":"wheel"}]
EOF
cat > "$TMP/go.json" <<'EOF'
{"Path":"example.com/app","Main":true,"GoVersion":"1.22"}
{"Path":"golang.org/x/text","Version":"v0.14.0","Update":{"Path":"golang.org/x/text","Version":"v0.16.0"}}
{"Path":"github.com/pkg/errors","Version":"v0.9.1"}
{"Path":"golang.org/x/sys","Version":"v0.1.0","Update":{"Path":"golang.org/x/sys","Version":"v0.2.0"},"Indirect":true}
{"Path":"github.com/spf13/cobra","Version":"v1.7.0","Update":{"Path":"github.com/spf13/cobra","Version":"v1.8.1"}}
EOF

# ── 1. every ecosystem, all tools present ────────────────────────────────────
P="$TMP/all"; mkdir -p "$P"
echo '{}' > "$P/package.json"; echo '[package]' > "$P/Cargo.toml"
printf '%s\n' '# app deps' 'requests>=2.0  # http' 'django==3.2.20' '-r more.txt' 'Zope_Interface' > "$P/requirements.txt"; echo 'module example.com/app' > "$P/go.mod"
stub npm 1 "$TMP/npm.json"     # npm outdated exits 1 when something is outdated
stub cargo 0 "$TMP/cargo.json"
stub pip 0 "$TMP/pip.json"
stub go 0 "$TMP/go.json"
BEFORE=$(cd "$P" && cat package.json Cargo.toml requirements.txt go.mod | cksum)
run "$P" "$TMP/out1" "$TMP/err1"; RC=$?
eq "exit 0 with every tool present" 0 "$RC"
eq "no skip lines when every tool works" "" "$(cat "$TMP/err1")"

eq "npm minor/patch grouped: severity" low "$(field "$TMP/out1" outdated:npm:minor-patch severity)"
eq "npm minor/patch grouped: update" minor "$(field "$TMP/out1" outdated:npm:minor-patch update)"
eq "npm minor/patch grouped: kind" dependency "$(field "$TMP/out1" outdated:npm:minor-patch kind)"
eq "npm minor/patch grouped: no package" null "$(field "$TMP/out1" outdated:npm:minor-patch package)"
eq "npm minor/patch detail lists both, sorted" "chalk 5.2.0 -> 5.3.0; lodash 4.17.20 -> 4.17.21" \
  "$(field "$TMP/out1" outdated:npm:minor-patch detail)"
eq "npm major express: severity" medium "$(field "$TMP/out1" outdated:npm:express:major severity)"
eq "npm major express: current" 4.18.2 "$(field "$TMP/out1" outdated:npm:express:major current)"
eq "npm major express: fixed is latest" 5.0.1 "$(field "$TMP/out1" outdated:npm:express:major fixed)"
eq "npm 0.x minor bump counts as major" major "$(field "$TMP/out1" outdated:npm:left:major update)"
eq "npm 'Removed' latest is ignored" MISSING "$(field "$TMP/out1" outdated:npm:gone:major key)"

eq "cargo minor/patch: serde once despite two members" "serde 1.0.150 -> 1.0.200" \
  "$(field "$TMP/out1" outdated:cargo:minor-patch detail)"
eq "cargo 0.2 -> 1.x is major" medium "$(field "$TMP/out1" outdated:cargo:tokio:major severity)"
eq "cargo up-to-date crate is not reported" MISSING "$(field "$TMP/out1" outdated:cargo:same:major key)"
eq "cargo source names the tool" cargo-outdated "$(field "$TMP/out1" outdated:cargo:minor-patch source)"

eq "pypi minor, names matched case- and separator-insensitively" \
  "requests 2.28.0 -> 2.32.3; zope.interface 6.0 -> 6.4" "$(field "$TMP/out1" outdated:pypi:minor-patch detail)"
eq "pypi major" 5.0.6 "$(field "$TMP/out1" outdated:pypi:Django:major fixed)"
eq "pypi: a package the project does not declare is not reported" MISSING \
  "$(field "$TMP/out1" outdated:pypi:ansible:major key)"
eq "pypi source names the tool" pip "$(field "$TMP/out1" outdated:pypi:minor-patch source)"

eq "go: direct minor updates grouped, main and indirect left out" \
  "github.com/spf13/cobra v1.7.0 -> v1.8.1; golang.org/x/text v0.14.0 -> v0.16.0" \
  "$(field "$TMP/out1" outdated:go:minor-patch detail)"
eq "go: a v0 minor bump is not a major (no caret rule in go)" MISSING \
  "$(field "$TMP/out1" outdated:go:golang.org/x/text:major key)"

eq "total findings: npm 3, cargo 2, pip 2, go 1" 8 "$(count "$TMP/out1")"
if python3 -c '
import json, sys
want = ["key","source","kind","severity","package","current","fixed","update","title","url","detail"]
for line in open(sys.argv[1]):
    assert sorted(json.loads(line)) == sorted(want), line
' "$TMP/out1"; then ok "every line has exactly the #482 schema fields"; else bad "schema fields"; fi

eq "go ran with the expected query" "list -m -u -json all" "$(cat "$TMP/calls.go")"
eq "go ran read-only: GOFLAGS carries -mod=readonly" "GOFLAGS=-mod=readonly" "$(cat "$TMP/env.go")"
eq "manifests untouched" "$BEFORE" "$(cd "$P" && cat package.json Cargo.toml requirements.txt go.mod | cksum)"
eq "no files created in the project" "Cargo.toml go.mod package.json requirements.txt" "$(cd "$P" && echo *)"

# pyproject.toml declarations count too ([project], optional deps, Poetry)
if python3 -c 'import tomllib' 2>/dev/null; then
  PP="$TMP/pyproj"; mkdir -p "$PP"
  cat > "$PP/pyproject.toml" <<'EOF2'
[project]
name = "app"
dependencies = ["requests>=2"]
[project.optional-dependencies]
web = ["Django<4"]
[tool.poetry.dependencies]
python = "^3.11"
ansible = "*"
EOF2
  run "$PP" "$TMP/outpp" "$TMP/errpp"
  eq "pyproject: [project] and optional deps are declared" "requests 2.28.0 -> 2.32.3" \
    "$(field "$TMP/outpp" outdated:pypi:minor-patch detail)"
  eq "pyproject: Poetry deps are declared" 11.0.0 "$(field "$TMP/outpp" outdated:pypi:ansible:major fixed)"
else
  echo "SKIP: pyproject parsing needs Python 3.11+ (tomllib)"
fi

# ── 2. stable keys: a second run gives the same keys ─────────────────────────
run "$P" "$TMP/out2" "$TMP/err2"
eq "keys are stable across runs" \
  "$(python3 -c 'import json,sys;print(sorted(json.loads(l)["key"] for l in open(sys.argv[1])))' "$TMP/out1")" \
  "$(python3 -c 'import json,sys;print(sorted(json.loads(l)["key"] for l in open(sys.argv[1])))' "$TMP/out2")"

# ── 3. pnpm is preferred when its lockfile is present ────────────────────────
P3="$TMP/pnpm"; mkdir -p "$P3"; echo '{}' > "$P3/package.json"; : > "$P3/pnpm-lock.yaml"
stub pnpm 1 "$TMP/npm.json"; rm -f "$TMP/calls.npm"
run "$P3" "$TMP/out3" "$TMP/err3"
eq "pnpm used with pnpm-lock.yaml" "outdated --format json" "$(cat "$TMP/calls.pnpm")"
eq "npm not called when pnpm is used" "" "$(cat "$TMP/calls.npm" 2>/dev/null)"
eq "pnpm findings keep the npm ecosystem key" pnpm "$(field "$TMP/out3" outdated:npm:minor-patch source)"
rm -f "$STUBS/pnpm"

# ── 4. missing tools: skip lines, exit 0, no findings ────────────────────────
rm -f "$STUBS"/*
run "$P" "$TMP/out4" "$TMP/err4"; RC=$?
eq "exit 0 with every tool missing" 0 "$RC"
eq "no findings with every tool missing" 0 "$(count "$TMP/out4")"
for s in npm cargo-outdated pip go; do
  if grep -q "^autocoder-security: skip $s: " "$TMP/err4"; then ok "skip line for $s"; else bad "skip line for $s: $(cat "$TMP/err4")"; fi
done

# cargo installed but cargo-outdated not: still a skip
cat > "$STUBS/cargo" <<EOF
#!$(command -v bash)
exit 101
EOF
chmod +x "$STUBS/cargo"
run "$P" "$TMP/out4b" "$TMP/err4b"
if grep -q '^autocoder-security: skip cargo-outdated: cargo-outdated not installed' "$TMP/err4b"; then
  ok "cargo without cargo-outdated is skipped"; else bad "cargo without cargo-outdated: $(cat "$TMP/err4b")"; fi
rm -f "$STUBS/cargo"

# a requirements file that names nothing: skip, never the whole environment
P4c="$TMP/noreq"; mkdir -p "$P4c"; printf '%s\n' '# nothing yet' '-r other.txt' > "$P4c/requirements.txt"
run "$P4c" "$TMP/out4c" "$TMP/err4c"
if grep -q '^autocoder-security: skip pip: no package names found' "$TMP/err4c"; then
  ok "requirements naming no packages is skipped"; else bad "empty requirements: $(cat "$TMP/err4c")"; fi

# URL and path lines: only a #egg= name counts; never a scheme or path fragment
P4d="$TMP/urls"; mkdir -p "$P4d"
printf '%s\n' 'https://example.com/pkgs/foo-1.0.tar.gz' './vendor/bar' \
  'git+https://example.com/x.git#egg=ansible' 'requests @ https://example.com/r.whl' > "$P4d/requirements.txt"
cat > "$TMP/urlpip.json" <<'EOF2'
[{"name":"https","version":"1.0","latest_version":"1.1"},
 {"name":"ansible","version":"9.0.0","latest_version":"11.0.0"},
 {"name":"requests","version":"2.28.0","latest_version":"2.32.3"}]
EOF2
stub pip 0 "$TMP/urlpip.json"
run "$P4d" "$TMP/out4d" "$TMP/err4d"
eq "URL line does not declare its scheme" "requests 2.28.0 -> 2.32.3" "$(field "$TMP/out4d" outdated:pypi:minor-patch detail)"
eq "#egg= names the package" 11.0.0 "$(field "$TMP/out4d" outdated:pypi:ansible:major fixed)"
rm -f "$STUBS/pip"

# an unreadable pyproject says why, rather than "no package names found"
P4e="$TMP/badtoml"; mkdir -p "$P4e"; echo 'this is [not toml' > "$P4e/pyproject.toml"
stub pip 0 "$TMP/pip.json"
run "$P4e" "$TMP/out4e" "$TMP/err4e"
if grep -q '^autocoder-security: skip pip: pyproject.toml not read: ' "$TMP/err4e"; then
  ok "unreadable pyproject names the reason"; else bad "unreadable pyproject: $(cat "$TMP/err4e")"; fi
rm -f "$STUBS/pip"

# ── 5. no manifests: silent, exit 0 ──────────────────────────────────────────
P5="$TMP/empty"; mkdir -p "$P5"
run "$P5" "$TMP/out5" "$TMP/err5"; RC=$?
eq "no manifests: exit 0" 0 "$RC"
eq "no manifests: no output" "" "$(cat "$TMP/out5")"
eq "no manifests: no skip lines" "" "$(cat "$TMP/err5")"

# ── 6. a tool that fails or prints garbage is skipped, others still report ───
echo 'this is not json' > "$TMP/garbage"
printf '' > "$TMP/empty.out"
stub npm 1 "$TMP/garbage"
cat > "$STUBS/go" <<EOF
#!$(command -v bash)
echo "go: network unreachable" >&2; exit 1
EOF
chmod +x "$STUBS/go"
stub pip 0 "$TMP/pip.json"
run "$P" "$TMP/out6" "$TMP/err6"; RC=$?
eq "failures: exit 0" 0 "$RC"
if grep -q '^autocoder-security: skip npm: unparseable output' "$TMP/err6"; then ok "garbage npm output is skipped"; else bad "garbage npm: $(cat "$TMP/err6")"; fi
if grep -q '^autocoder-security: skip go: go: network unreachable' "$TMP/err6"; then ok "failing go is skipped with its error"; else bad "failing go: $(cat "$TMP/err6")"; fi
eq "pip still reports beside the failures" 2 "$(count "$TMP/out6")"

# a tool that fails silently (non-zero exit, no output at all) is a skip, not "clean"
printf '' > "$TMP/nothing"; rm -f "$STUBS"/*
stub npm 1 "$TMP/nothing"
P6b="$TMP/silent"; mkdir -p "$P6b"; echo '{}' > "$P6b/package.json"
run "$P6b" "$TMP/out6b" "$TMP/err6b"
if grep -q '^autocoder-security: skip npm: exited 1 with no output' "$TMP/err6b"; then
  ok "silent failure is reported as a skip"; else bad "silent failure: $(cat "$TMP/err6b")"; fi

# npm reports a registry failure as an error object on stdout
echo '{"error":{"code":"ECONNREFUSED","summary":"request to registry failed"}}' > "$TMP/npmerr.json"
stub npm 1 "$TMP/npmerr.json"
run "$P6b" "$TMP/out6c" "$TMP/err6c"
if grep -q '^autocoder-security: skip npm: tool error: ECONNREFUSED' "$TMP/err6c"; then
  ok "npm error object is reported as a skip"; else bad "npm error object: $(cat "$TMP/err6c")"; fi
eq "npm error object: no findings" "" "$(cat "$TMP/out6c")"

# whitespace-only output from a failing tool is no output, not a clean scan
printf '  \n\n' > "$TMP/blank"; stub npm 1 "$TMP/blank"
run "$P6b" "$TMP/out6g" "$TMP/err6g"
if grep -q '^autocoder-security: skip npm: exited 1 with no output' "$TMP/err6g"; then
  ok "whitespace-only output is a skip"; else bad "whitespace-only: $(cat "$TMP/err6g")"; fi

# credentials in a tool's error text never reach the skip line
cat > "$STUBS/npm" <<EOF2
#!$(command -v bash)
echo "request to https://ci-bot:s3cr3t-token@registry.example.invalid/x failed" >&2; exit 1
EOF2
chmod +x "$STUBS/npm"
run "$P6b" "$TMP/out6h" "$TMP/err6h"
if grep -q 'https://\*\*\*@registry.example.invalid' "$TMP/err6h" && ! grep -q 's3cr3t' "$TMP/err6h"; then
  ok "credentials in stderr are masked"; else bad "credentials: $(cat "$TMP/err6h")"; fi
echo '{"error":{"code":"E401","summary":"auth failed for https://u:tok@registry.example.invalid"}}' > "$TMP/npmauth.json"
stub npm 1 "$TMP/npmauth.json"
run "$P6b" "$TMP/out6i" "$TMP/err6i"
if grep -q 'E401' "$TMP/err6i" && ! grep -q 'u:tok' "$TMP/err6i"; then
  ok "credentials in an npm error summary are masked"; else bad "summary credentials: $(cat "$TMP/err6i")"; fi

# the mask runs before the 200-character cut, and covers / and @ in a password
PAD=$(printf 'x%.0s' $(seq 1 180))
cat > "$STUBS/npm" <<EOF2
#!$(command -v bash)
echo "$PAD https://ci:SECRETPART1234567890abcdefghijklmnop@reg.example.invalid/x" >&2
echo "also https://ci:pa/ss-LEAKTAIL@reg.example.invalid and https://ci:pa@ss-LEAKTAIL2@reg.example.invalid" >&2
exit 1
EOF2
chmod +x "$STUBS/npm"
run "$P6b" "$TMP/out6j" "$TMP/err6j"
if grep -q 'skip npm: ' "$TMP/err6j" && ! grep -qE 'SECRETPART|LEAKTAIL|ci:' "$TMP/err6j"; then
  ok "credentials past the cut, and with / or @ in them, are masked"; else bad "long/odd credentials: $(cat "$TMP/err6j")"; fi
cat > "$STUBS/npm" <<EOF2
#!$(command -v bash)
echo "$PAD$PAD https://ci:LATESECRET@reg.example.invalid/x" >&2; exit 1
EOF2
run "$P6b" "$TMP/out6k" "$TMP/err6k"
if ! grep -q 'LATESECRET' "$TMP/err6k"; then ok "a credential beyond 200 characters never leaks"; else bad "late credential: $(cat "$TMP/err6k")"; fi

LONGPW=$(printf 'P%.0s' $(seq 1 5000))
cat > "$STUBS/npm" <<EOF2
#!$(command -v bash)
echo "short https://ci:${LONGPW}@reg.example.invalid/x" >&2; exit 1
EOF2
run "$P6b" "$TMP/out6m" "$TMP/err6m"
if grep -q 'skip npm: short https://\*\*\*@' "$TMP/err6m" && ! grep -q 'PPPP' "$TMP/err6m"; then
  ok "a credential longer than the raw cap is still masked"; else bad "long credential: $(head -c 300 "$TMP/err6m")"; fi

# #496: three silent passes closed
# an npm error object with neither code nor summary is still a failure
echo '{"error":{"message":"registry unreachable"}}' > "$TMP/npmmsg.json"; stub npm 1 "$TMP/npmmsg.json"
run "$P6b" "$TMP/out6p" "$TMP/err6p"
if grep -q '^autocoder-security: skip npm: tool error: registry unreachable' "$TMP/err6p" && [ ! -s "$TMP/out6p" ]; then
  ok "an npm error object without code or summary is a skip"; else bad "message-only npm error: $(cat "$TMP/err6p")"; fi
rm -f "$STUBS/npm"
# a comment that mentions #egg= declares nothing; a URL's #egg= fragment still does
P496="$TMP/egg496"; mkdir -p "$P496"
printf '%s\n' 'requests==2.0  # see #egg=ghost' 'git+https://example.invalid/x.git#egg=ansible' > "$P496/requirements.txt"
cat > "$TMP/egg.json" <<'EOF2'
[{"name":"ghost","version":"1.0","latest_version":"2.0"},{"name":"ansible","version":"9.0.0","latest_version":"11.0.0"},{"name":"requests","version":"2.0","latest_version":"2.1"}]
EOF2
stub pip 0 "$TMP/egg.json"
run "$P496" "$TMP/out6q" "$TMP/err6q"
eq "a comment's #egg= declares nothing" MISSING "$(field "$TMP/out6q" outdated:pypi:ghost:major key)"
eq "a URL's #egg= still declares its package" 11.0.0 "$(field "$TMP/out6q" outdated:pypi:ansible:major fixed)"
# an unreadable pyproject.toml beside a requirements file that names packages is reported, and
# the named packages are still checked
echo 'this is [not toml' > "$P496/pyproject.toml"
run "$P496" "$TMP/out6r" "$TMP/err6r"
if grep -q '^autocoder-security: skip pip: pyproject.toml not read: ' "$TMP/err6r"; then
  ok "an unreadable pyproject.toml is reported even when requirements name packages"; else bad "pyproject beside requirements: $(cat "$TMP/err6r")"; fi
eq "the requirements' packages are still checked" "requests 2.0 -> 2.1" "$(field "$TMP/out6r" outdated:pypi:minor-patch detail)"
rm -f "$STUBS/pip"
# #504: a space in a URL password is masked whole, and before the 200-character cut (the secret
# straddles the cut, so a mask that ran after it would leave a prefix behind)
PAD170=$(printf 'x%.0s' $(seq 1 170))
cat > "$STUBS/npm" <<EOF2
#!$(command -v bash)
echo "$PAD170 https://ci:pass word-SPACETAIL@reg.example.invalid/x" >&2; exit 1
EOF2
chmod +x "$STUBS/npm"
run "$P6b" "$TMP/out6n" "$TMP/err6n"
if grep -q 'skip npm: ' "$TMP/err6n" && ! grep -qE 'pass|SPACETAIL' "$TMP/err6n" && grep -q 'https://\*\*\*@' "$TMP/err6n"; then
  ok "a space in a URL password is masked whole, before the cut"; else bad "spaced password: $(head -c 300 "$TMP/err6n")"; fi
# a password holding both @ and a space (fails if the two masks run in the other order), and one
# split across a newline in the tool's output
cat > "$STUBS/npm" <<EOF2
#!$(command -v bash)
echo "fetch https://ci:p@ss wo-ATSPACE@reg.example.invalid/x" >&2
printf 'GET https://ci:pass\nword-NEWLINE@reg.example.invalid/y\n' >&2; exit 1
EOF2
run "$P6b" "$TMP/out6o" "$TMP/err6o"
if grep -q 'skip npm: ' "$TMP/err6o" && ! grep -qE 'ss wo|ATSPACE|pass|NEWLINE' "$TMP/err6o"; then
  ok "a password with @ and a space, or split across lines, is masked whole"; else bad "@+space / newline password: $(head -c 300 "$TMP/err6o")"; fi

# NUL-only output is not empty: it reaches the parser and is a skip
printf '\0\0\0\0' > "$TMP/nul"; stub npm 0 "$TMP/nul"
run "$P6b" "$TMP/out6l" "$TMP/err6l"
if grep -q '^autocoder-security: skip npm: ' "$TMP/err6l"; then ok "NUL-only output is a skip"; else bad "NUL-only: $(cat "$TMP/err6l")"; fi

# a dependency literally named "error" is data, not npm's failure object
echo '{"error":{"current":"1.0.0","wanted":"1.0.1","latest":"1.0.1","location":"node_modules/error"}}' > "$TMP/errdep.json"
stub npm 1 "$TMP/errdep.json"
run "$P6b" "$TMP/out6f" "$TMP/err6f"
eq "a package named error is reported" "error 1.0.0 -> 1.0.1" "$(field "$TMP/out6f" outdated:npm:minor-patch detail)"
eq "a package named error is not a skip" "" "$(cat "$TMP/err6f")"

# a prerelease or pseudo-version behind the release of the same number is behind
cat > "$TMP/pre.json" <<'EOF2'
{"beta": {"current": "2.0.0-rc.1", "latest": "2.0.0"},
 "newer": {"current": "2.0.0", "latest": "2.1.0-beta.1"}}
EOF2
stub npm 1 "$TMP/pre.json"
run "$P6b" "$TMP/out6d" "$TMP/err6d"
eq "prerelease behind its release is a minor update" "beta 2.0.0-rc.1 -> 2.0.0; newer 2.0.0 -> 2.1.0-beta.1" \
  "$(field "$TMP/out6d" outdated:npm:minor-patch detail)"
cat > "$TMP/pseudo.json" <<'EOF2'
{"Path":"example.com/x","Version":"v0.0.0-20200101000000-aaaaaaaaaaaa","Update":{"Path":"example.com/x","Version":"v0.0.0-20240101000000-bbbbbbbbbbbb"}}
EOF2
stub go 0 "$TMP/pseudo.json"
P6e="$TMP/gopseudo"; mkdir -p "$P6e"; echo 'module m' > "$P6e/go.mod"
run "$P6e" "$TMP/out6e" "$TMP/err6e"
eq "newer go pseudo-version is reported" minor "$(field "$TMP/out6e" outdated:go:minor-patch update)"

# ── 7. nothing outdated: no findings ─────────────────────────────────────────
rm -f "$STUBS"/*
echo '{}' > "$TMP/none.json"; stub npm 0 "$TMP/none.json"
P7="$TMP/clean"; mkdir -p "$P7"; echo '{}' > "$P7/package.json"
run "$P7" "$TMP/out7" "$TMP/err7"
eq "nothing outdated: no findings" "" "$(cat "$TMP/out7")"
eq "nothing outdated: no skip line" "" "$(cat "$TMP/err7")"

# ── 8. it never touches the issue layer ──────────────────────────────────────
if grep -qE 'issue-fns|issue_(create|update|comment|close)|gh ' "$SCRIPT"; then
  bad "script references the issue layer"; else ok "script never references the issue layer"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
