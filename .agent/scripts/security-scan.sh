#!/bin/bash
# security-scan.sh — collect open security findings for a repo and print them as JSON
# lines (#485, a sub-task of #482). It never writes to the issue tracker:
# security-file-findings.sh turns these lines into issues.
#
# USAGE:
#   security-scan.sh [--repo DIR] [--sources LIST] [--timeout SECONDS]
#
#   --repo DIR       the checkout to scan (default: the current directory's repo)
#   --sources LIST   comma-separated subset of the sources below (default: all)
#   --timeout SECS   cap on each external command (default 300,
#                    AUTOCODER_SECURITY_TIMEOUT)
#
# SOURCES:
#   dependabot       GitHub Dependabot alerts        (gh api, GitHub remote only)
#   code-scanning    GitHub code scanning alerts     (gh api, GitHub remote only)
#   secret-scanning  GitHub secret scanning alerts   (gh api, GitHub remote only)
#   npm-audit        npm audit --json                (package-lock.json or npm-shrinkwrap.json)
#   pnpm-audit       pnpm audit --json               (pnpm-lock.yaml)
#   cargo-audit      cargo audit --json              (Cargo.lock)
#   pip-audit        pip-audit -f json -r <file>     (requirements*.txt) with --no-deps
#                    --disable-pip: it audits the pinned requirements as written and never
#                    resolves or builds them, so no third-party build code runs (#509; the
#                    fix-loop gate runs this unattended). What it cannot audit is a skip line,
#                    never a clean pass: an unpinned requirement (pip-audit refuses the file), a
#                    URL, editable or private-index requirement (pip-audit audits the rest and
#                    names it as skipped), or a -r/-c include (audited as empty without
#                    resolution, so the scan refuses the file itself).
#                    AUTOCODER_PIP_AUDIT_RESOLVE=1 restores resolution in a temporary venv
#                    (transitive dependencies too; it builds sdists, so only where trusted).
#   govulncheck      govulncheck -scan=module -json  (go.mod; reads the module graph with
#                                                     GOTOOLCHAIN=local, so it compiles no
#                                                     package and fetches no toolchain; a
#                                                     go.mod needing a newer Go is skipped)
#   osv-scanner      osv-scanner --format json -r .  (any lockfile it recognises)
#
# OUTPUT: one JSON object per finding on stdout, in the finding schema of #482's design
# note: key, source, kind ("security"), severity (critical|high|medium|low), package,
# current, fixed, update (null), title, url, detail. Output is sorted by key.
#
# KEYS are stable across runs, so the filer can deduplicate:
#   vuln:<ecosystem>:<package>:<advisory>   a vulnerable dependency, whichever source
#                                           found it; <advisory> is the GHSA id when one is
#                                           known, so Dependabot and a local scanner that
#                                           report the same advisory give the same key
#   code-scanning:<alert number>
#   secret-scanning:<alert number>
# Two sources reporting one key give one line: the highest severity wins and `source`
# lists both.
#
# DEGRADES, never fails: a source that cannot run (no gh, not a GitHub remote, a 403 or 404
# from the API, a scanner that is not installed, no matching manifest, output that is not
# JSON) prints one line on stderr,
#   autocoder-security: skip <source>: <reason>
# and the scan goes on. Exit 0 unless the arguments are bad (exit 2).
#
# A secret scanning alert's secret value is never printed: only its type, number and URL.

set -u

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

REPO="" SOURCES="" TIMEOUT="${AUTOCODER_SECURITY_TIMEOUT:-300}"
while [ $# -gt 0 ]; do
  case "$1" in
    --repo|--sources|--timeout) [ $# -ge 2 ] || usage ;;
  esac
  case "$1" in
    --repo)    REPO="$2"; shift 2 ;;
    --sources) SOURCES="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "security-scan.sh: unknown argument: $1" >&2; usage ;;
  esac
done
case "$TIMEOUT" in ''|*[!0-9]*) echo "security-scan.sh: --timeout must be a number of seconds" >&2; exit 2 ;; esac

ALL_SOURCES="dependabot code-scanning secret-scanning npm-audit pnpm-audit cargo-audit pip-audit govulncheck osv-scanner"
if [ -n "$SOURCES" ]; then
  for s in ${SOURCES//,/ }; do
    case " $ALL_SOURCES " in *" $s "*) ;; *) echo "security-scan.sh: unknown source: $s" >&2; exit 2 ;; esac
  done
  WANT=" ${SOURCES//,/ } "
else
  WANT=" $ALL_SOURCES "
fi
wanted() { case "$WANT" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# Mask credentials in text bound for stderr (#497, #501), the same shapes as the
# Python mask() below. A value is a "quoted string", a 'quoted string' or one word.
#   scheme://user:pass@host     URL userinfo, greedy to the last @ in the word; a
#                               user:password one to the last @ on the line (#500)
#   user:pass@host              no scheme; the password may not hold /
#   Bearer|Basic <cred>         any case, and "Authorization: token <cred>"
#   --password=<v> --token <v>  and similar flags
#   password=<v> Token: <v>     and similar keys (lower, Capitalised or UPPER), = or :
mask_secrets() {
  local v="(\"[^\"]*\"|'[^']*'|[^[:space:]\"',;]+)"
  local auth="([Bb][Ee][Aa][Rr][Ee][Rr]|[Bb][Aa][Ss][Ii][Cc])"
  local flag="(password|passwd|pass|token|access-token|auth-token|api-key|apikey|secret)"
  local key="([Pp]assword|[Pp]asswd|[Tt]oken|[Aa]ccess_token|[Aa]uth_token|[Aa]ccess-token|[Aa]uth-token|[Aa]pi_key|[Aa]pi-key|[Aa]pikey|[Ss]ecret|PASSWORD|PASSWD|TOKEN|ACCESS_TOKEN|AUTH_TOKEN|API_KEY|APIKEY|SECRET)"
  # A user:password userinfo is masked to the last @ on the line first, so a space in the
  # password does not split the match and leave a prefix of it behind (#500).
  sed -E \
    -e 's#://[^/@[:space:]]*:.*@#://***@#' \
    -e "s#((^|[^[:alnum:]_])${auth}[[:space:]]+)${v}#\\1***#g" \
    -e "s#([Aa]uthorization:[[:space:]]*([Tt]oken|TOKEN)[[:space:]]+)${v}#\\1***#g" \
    -e "s#(--?${flag}(=|[[:space:]]+))${v}#\\1***#g" \
    -e "s#((^|[^[:alnum:]_-])${key}[[:space:]]*[:=][[:space:]]*)${v}#\\1***#g" \
    -e "s#(^|[[:space:]\"'(<=,])[^[:space:]:/@\"'(<=,]+:[^[:space:]/\"']*@#\\1***@#g" \
    -e 's#://[^[:space:]]*@#://***@#g'
}
skip() { echo "autocoder-security: skip $1: $(printf '%s' "$2" | mask_secrets)" >&2; }

REPO=$(git -C "${REPO:-.}" rev-parse --show-toplevel 2>/dev/null) || {
  echo "security-scan.sh: not a git checkout: ${REPO:-.}" >&2; exit 2; }
cd "$REPO" || exit 2

# timeout is GNU coreutils; stock macOS has none (gtimeout with Homebrew coreutils).
if command -v timeout >/dev/null 2>&1; then TIMEOUT_BIN=timeout
elif command -v gtimeout >/dev/null 2>&1; then TIMEOUT_BIN=gtimeout
else TIMEOUT_BIN=""; fi
capped() {
  if [ -n "$TIMEOUT_BIN" ]; then "$TIMEOUT_BIN" -k 5 "$TIMEOUT" "$@"; else "$@"; fi
}
# The first line of a command's stderr, trimmed, as a skip reason.
reason_from() {
  local r
  # Mask credentials before the reason is cut, so a cut cannot leave a password's
  # head unmasked (#497, #501). The URL mask is greedy to the last @ in the word, so a
  # password holding / or @ is masked whole; it may over-mask a URL path, never under-mask.
  r=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | head -1 | tr -d '\r' \
      | mask_secrets | cut -c1-200)
  printf '%s' "${r:-exit $2}"
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/autocoder-security-scan.XXXXXX") || exit 0
trap 'rm -rf "$WORK"' EXIT
export GH_PROMPT_DISABLED=1

# ── GitHub alert APIs ────────────────────────────────────────────────────────
GH_REPO=""
case "$(git config --get remote.origin.url 2>/dev/null)" in
  *github.com[:/]*)
    GH_REPO=$(git config --get remote.origin.url | sed -E 's#^.*github\.com[:/]+##; s#\.git$##; s#/+$##')
    case "$GH_REPO" in */*) ;; *) GH_REPO="" ;; esac
    ;;
esac

gh_alerts() {  # <source> <api path segment> [extra query]
  local src="$1" seg="$2" extra="${3:-}" rc
  wanted "$src" || return 0
  if [ -z "$GH_REPO" ]; then skip "$src" "origin is not a GitHub remote"; return 0; fi
  if ! command -v gh >/dev/null 2>&1; then skip "$src" "gh is not installed"; return 0; fi
  capped gh api --paginate "repos/${GH_REPO}/${seg}/alerts?state=open&per_page=100${extra}" \
    > "$WORK/$src.json" 2> "$WORK/$src.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    skip "$src" "$(reason_from "$WORK/$src.err" "$rc")"
    rm -f "$WORK/$src.json"
  fi
}
gh_alerts dependabot dependabot
gh_alerts code-scanning code-scanning
# hide_secret keeps the secret's value out of the response, so it never reaches disk.
gh_alerts secret-scanning secret-scanning "&hide_secret=true"

# ── Ecosystem scanners ───────────────────────────────────────────────────────
# Scanners exit non-zero when they find something, so the exit code is not a failure
# signal: output that parses as JSON is the result, anything else is a skip.
run_scanner() {  # <source> <command...>
  local src="$1"; shift
  capped "$@" > "$WORK/$src.json" 2> "$WORK/$src.err"
  local rc=$?
  if [ ! -s "$WORK/$src.json" ]; then
    skip "$src" "$(reason_from "$WORK/$src.err" "$rc")"
    rm -f "$WORK/$src.json"
  fi
}
need_tool() {  # <source> <tool>
  command -v "$2" >/dev/null 2>&1 && return 0
  skip "$1" "$2 is not installed"; return 1
}

if wanted npm-audit; then
  if [ -f package-lock.json ] || [ -f npm-shrinkwrap.json ]; then
    need_tool npm-audit npm && run_scanner npm-audit npm audit --json
  else
    skip npm-audit "no package-lock.json or npm-shrinkwrap.json"
  fi
fi
if wanted pnpm-audit; then
  if [ -f pnpm-lock.yaml ]; then
    need_tool pnpm-audit pnpm && run_scanner pnpm-audit pnpm audit --json
  else
    skip pnpm-audit "no pnpm-lock.yaml"
  fi
fi
if wanted cargo-audit; then
  if [ -f Cargo.lock ]; then
    if need_tool cargo-audit cargo; then
      if cargo audit --version >/dev/null 2>&1; then
        run_scanner cargo-audit cargo audit --json
      else
        skip cargo-audit "cargo-audit is not installed"
      fi
    fi
  else
    skip cargo-audit "no Cargo.lock"
  fi
fi
if wanted pip-audit; then
  REQS=()
  for req in requirements*.txt; do [ -f "$req" ] && REQS+=("$req"); done
  if [ "${#REQS[@]}" -eq 0 ]; then
    skip pip-audit "no requirements*.txt"
  elif need_tool pip-audit pip-audit; then
    i=0
    for req in "${REQS[@]}"; do
      i=$((i + 1))
      # #509: never build third-party code unless resolution is asked for explicitly.
      if [ "${AUTOCODER_PIP_AUDIT_RESOLVE:-0}" = 1 ]; then
        capped pip-audit -f json -r "$req" > "$WORK/pip-audit.$i.json" 2> "$WORK/pip-audit.$i.err"
      # -r/-c with the value attached or apart, and pip's unambiguous long-option abbreviations
      # (--requirem…, --cons…); --require-hashes and --config-settings are not includes.
      elif grep -qE '^[[:space:]]*(-[rc]|--requirem[a-z]*|--cons[a-z]*)' "$req"; then
        # Without resolution pip-audit audits an include as empty and reports it clean.
        skip pip-audit "$req: includes another requirements file (-r/-c), which is not audited without resolution; set AUTOCODER_PIP_AUDIT_RESOLVE=1 where its requirements are trusted"
        continue
      else
        capped pip-audit -f json --no-deps --disable-pip -r "$req" > "$WORK/pip-audit.$i.json" 2> "$WORK/pip-audit.$i.err"
      fi
      rc=$?
      # pip-audit prints a WARNING before its ERROR; the ERROR is the reason.
      errf="$WORK/pip-audit.$i.err"
      if grep -q '^ERROR' "$errf" 2>/dev/null; then
        grep '^ERROR' "$errf" | sed 's/^ERROR:pip_audit[^:]*://' > "$WORK/pip-audit.$i.error" && errf="$WORK/pip-audit.$i.error"
      fi
      if [ ! -s "$WORK/pip-audit.$i.json" ]; then
        skip pip-audit "$req: $(reason_from "$errf" "$rc")"
        rm -f "$WORK/pip-audit.$i.json"
      fi
    done
  fi
fi
if wanted govulncheck; then
  if [ -f go.mod ]; then
    # A symbol scan loads packages through `go list -export`, which compiles the
    # dependencies (cgo included) and may fetch a toolchain: third-party build code,
    # run unattended on every worker tick (#511, as #509 for pip-audit). By default
    # scan the module graph only: every advisory against a required module, without
    # whether the code calls it. AUTOCODER_GOVULNCHECK_SYMBOL=1 restores the symbol
    # scan where the module's dependencies are trusted.
    if need_tool govulncheck govulncheck; then
      if [ "${AUTOCODER_GOVULNCHECK_SYMBOL:-}" = 1 ]; then
        run_scanner govulncheck govulncheck -json ./...
      else
        run_scanner govulncheck env GOTOOLCHAIN=local govulncheck -scan=module -json ./...
      fi
    fi
  else
    skip govulncheck "no go.mod"
  fi
fi
if wanted osv-scanner; then
  need_tool osv-scanner osv-scanner && run_scanner osv-scanner osv-scanner --format json -r .
fi

# ── Map every collected result to finding lines ──────────────────────────────
python3 -I - "$WORK" <<'PY'
import glob, json, os, re, sys

work = sys.argv[1]
SEV_ORDER = {"low": 0, "medium": 1, "high": 2, "critical": 3}
ECOSYSTEMS = {"rust": "cargo", "crates.io": "cargo", "cargo": "cargo",
              "pip": "pypi", "pypi": "pypi", "go": "go", "gomod": "go",
              "npm": "npm", "rubygems": "rubygems", "maven": "maven",
              "nuget": "nuget", "composer": "composer", "packagist": "composer"}
GHSA = re.compile(r"GHSA(-[0-9a-z]{4}){3}", re.I)

# Credential shapes, as mask_secrets in the shell part (#497, #501).
_V = r"""("[^"]*"|'[^']*'|[^\s"',;]+)"""
_FLAG = r"(?:password|passwd|pass|token|access-token|auth-token|api-key|apikey|secret)"
_KEY = (r"(?:[Pp]assword|[Pp]asswd|[Tt]oken|[Aa]ccess_token|[Aa]uth_token|[Aa]ccess-token|[Aa]uth-token"
        r"|[Aa]pi_key|[Aa]pi-key|[Aa]pikey|[Ss]ecret|PASSWORD|PASSWD|TOKEN|ACCESS_TOKEN|AUTH_TOKEN|API_KEY|APIKEY|SECRET)")
SECRET_SUBS = [
    # A user:password userinfo is masked to the last @ on its line first, so a space in the
    # password does not split the match and leave a prefix of it behind (#500).
    (re.compile(r"://[^/@\s]*:[^\n]*@"), "://***@"),
    (re.compile(r"((?:^|[^A-Za-z0-9_])(?:[Bb][Ee][Aa][Rr][Ee][Rr]|[Bb][Aa][Ss][Ii][Cc])\s+)" + _V), r"\1***"),
    (re.compile(r"([Aa]uthorization:\s*(?:[Tt]oken|TOKEN)\s+)" + _V), r"\1***"),
    (re.compile(r"(--?" + _FLAG + r"(?:=|\s+))" + _V), r"\1***"),
    (re.compile(r"((?:^|[^A-Za-z0-9_-])" + _KEY + r"\s*[:=]\s*)" + _V), r"\1***"),
    (re.compile(r"(^|[\s\"'(<=,])[^\s:/@\"'(<=,]+:[^\s/\"']*@"), r"\1***@"),
    (re.compile(r"://\S*@"), "://***@"),  # greedy to the last @ in the word: a password may hold / or @ (#497)
]

def mask(text):
    for pat, repl in SECRET_SUBS:
        text = pat.sub(repl, text)
    return text

def skip(src, why):
    why = mask(str(why))[:200]  # a scanner's own error text may hold a URL with credentials
    print(f"autocoder-security: skip {src}: {why}", file=sys.stderr)

def documents(path):
    """Every top-level JSON value in the file: gh --paginate concatenates arrays and
    govulncheck streams objects, so a file may hold more than one."""
    text = open(path, encoding="utf-8", errors="replace").read()
    dec, i, out = json.JSONDecoder(), 0, []
    while True:
        while i < len(text) and text[i].isspace():
            i += 1
        if i >= len(text):
            return out
        val, i = dec.raw_decode(text, i)
        out.append(val)

def items(docs):
    for d in docs:
        if isinstance(d, list):
            yield from d
        else:
            yield d

def sev(raw, default="medium"):
    s = str(raw or "").strip().lower()
    s = {"moderate": "medium", "info": "low", "none": "low", "warning": "medium",
         "error": "high", "note": "low", "unknown": ""}.get(s, s)
    if s in SEV_ORDER:
        return s
    try:  # a CVSS base score
        n = float(s)
        return "critical" if n >= 9 else "high" if n >= 7 else "medium" if n >= 4 else "low"
    except ValueError:
        return default

def eco(raw):
    s = str(raw or "").strip().lower()
    return ECOSYSTEMS.get(s, s or "unknown")

def advisory(primary, aliases=(), url=""):
    for cand in [primary, *(aliases or []), url]:
        m = GHSA.search(str(cand or ""))
        if m:
            return "GHSA" + m.group(0)[4:].lower()  # GitHub's canonical spelling
    return str(primary)

findings = {}

def add(source, key, severity, package, current, fixed, title, url, detail):
    f = {"key": key, "source": source, "kind": "security", "severity": severity,
         "package": package, "current": current, "fixed": fixed, "update": None,
         "title": title, "url": url, "detail": detail}
    old = findings.get(key)
    if old is None:
        findings[key] = f
        return
    srcs = old["source"].split(",")
    if source not in srcs:
        old["source"] = ",".join(srcs + [source])
    if SEV_ORDER[severity] > SEV_ORDER[old["severity"]]:
        old["severity"] = severity
    for k in ("current", "fixed", "url"):
        if not old.get(k) and f.get(k):
            old[k] = f[k]

def vuln(source, ecosystem, pkg, adv, severity, current, fixed, summary, url, detail):
    key = f"vuln:{eco(ecosystem)}:{pkg}:{adv}"
    title = f"{pkg}: {summary} ({adv})" if summary else f"{pkg}: {adv}"
    add(source, key, severity, pkg, current, fixed, title[:200], url, detail)

def dependabot(docs):
    for a in items(docs):
        if not isinstance(a, dict) or "number" not in a:
            continue
        adv = a.get("security_advisory") or {}
        v = a.get("security_vulnerability") or {}
        pkg = (v.get("package") or (a.get("dependency") or {}).get("package") or {})
        fixed = (v.get("first_patched_version") or {}).get("identifier")
        ids = [i.get("value") for i in adv.get("identifiers") or [] if isinstance(i, dict)]
        vuln("dependabot", pkg.get("ecosystem"), pkg.get("name") or "unknown",
             advisory(adv.get("ghsa_id") or a["number"], ids),
             sev(v.get("severity") or adv.get("severity")), None, fixed,
             adv.get("summary") or "", a.get("html_url"),
             "Vulnerable range: %s. Manifest: %s." % (
                 v.get("vulnerable_version_range") or "unknown",
                 (a.get("dependency") or {}).get("manifest_path") or "unknown"))

def code_scanning(docs):
    for a in items(docs):
        if not isinstance(a, dict) or "number" not in a:
            continue
        rule = a.get("rule") or {}
        loc = ((a.get("most_recent_instance") or {}).get("location") or {})
        where = loc.get("path") or "unknown"
        if loc.get("start_line"):
            where += f":{loc['start_line']}"
        name = rule.get("description") or rule.get("name") or rule.get("id") or "alert"
        add("code-scanning", f"code-scanning:{a['number']}",
            sev(rule.get("security_severity_level") or rule.get("severity")),
            None, None, None, f"Code scanning: {name} at {where}"[:200], a.get("html_url"),
            "Rule %s (%s). Location: %s." % (
                rule.get("id") or "unknown",
                ((a.get("tool") or {}).get("name") or "unknown tool"), where))

def secret_scanning(docs):
    for a in items(docs):
        if not isinstance(a, dict) or "number" not in a:
            continue
        # Never the "secret" field: only what identifies the alert.
        kind = a.get("secret_type_display_name") or a.get("secret_type") or "secret"
        add("secret-scanning", f"secret-scanning:{a['number']}", "critical",
            None, None, None, f"Secret exposed in the repository: {kind}"[:200],
            a.get("html_url"),
            "Revoke and rotate the credential first, then remove it from the code and "
            "resolve the alert. Its value is deliberately not copied here.")

class Unrecognised(Exception):
    """The output parsed, but is not a report: an error object, or a shape we do not know.
    Reported as a skip, so a failed run never reads as a clean one."""

def npm_like(source, docs):
    for d in docs:
        if not isinstance(d, dict):
            raise Unrecognised("no audit report")
        if isinstance(d.get("error"), dict):  # npm/pnpm --json print failures as JSON
            e = d["error"]
            raise Unrecognised(" ".join(str(x) for x in (e.get("code"), e.get("summary") or e.get("message")) if x) or "audit failed")
        if not isinstance(d.get("vulnerabilities"), dict) and not isinstance(d.get("advisories"), dict):
            raise Unrecognised("no audit report")
        if isinstance(d.get("vulnerabilities"), dict):  # npm 7+
            for name, v in d["vulnerabilities"].items():
                fix = v.get("fixAvailable")
                fixed = fix.get("version") if isinstance(fix, dict) and fix.get("name") == name else None
                for via in v.get("via") or []:
                    if not isinstance(via, dict):
                        continue  # a string names the dependency it comes through
                    vuln(source, "npm", via.get("name") or name,
                         advisory(via.get("source"), (), via.get("url")),
                         sev(via.get("severity") or v.get("severity")), None, fixed,
                         via.get("title") or "", via.get("url"),
                         f"Vulnerable range: {via.get('range') or v.get('range') or 'unknown'}.")
        if isinstance(d.get("advisories"), dict):  # npm 6, pnpm
            for aid, a in d["advisories"].items():
                current = next((f.get("version") for f in a.get("findings") or [] if f.get("version")), None)
                vuln(source, "npm", a.get("module_name") or "unknown",
                     advisory(a.get("github_advisory_id") or aid, a.get("cves") or [], a.get("url")),
                     sev(a.get("severity")), current, a.get("patched_versions"),
                     a.get("title") or "", a.get("url"),
                     f"Vulnerable versions: {a.get('vulnerable_versions') or 'unknown'}.")

def cargo_audit(docs):
    for d in docs:
        if not isinstance(d, dict) or not isinstance(d.get("vulnerabilities"), dict):
            raise Unrecognised("no audit report")
        for v in (((d or {}).get("vulnerabilities") or {}).get("list") or []):
            adv = v.get("advisory") or {}
            pkg = v.get("package") or {}
            # advisory.cvss is a CVSS vector, not a score; RustSec has no severity field.
            vuln("cargo-audit", "cargo", pkg.get("name") or adv.get("package") or "unknown",
                 advisory(adv.get("id"), adv.get("aliases") or [], adv.get("url")),
                 sev(adv.get("severity")),
                 pkg.get("version"), ", ".join((v.get("versions") or {}).get("patched") or []) or None,
                 adv.get("title") or "", adv.get("url") or (f"https://rustsec.org/advisories/{adv['id']}" if adv.get("id") else None),
                 f"Advisory {adv.get('id') or 'unknown'}.")

def pip_audit(docs):
    for d in docs:
        deps = d.get("dependencies") if isinstance(d, dict) else d
        if not isinstance(deps, list):
            raise Unrecognised("no audit report")
        for dep in deps or []:
            if dep.get("skip_reason"):
                # #509: a URL, editable or private-index requirement pip-audit could not audit.
                skip("pip-audit", f"{dep.get('name') or 'unknown'}: {dep['skip_reason']}")
            for v in dep.get("vulns") or []:
                fixes = v.get("fix_versions") or []
                vuln("pip-audit", "pypi", dep.get("name") or "unknown",
                     advisory(v.get("id"), v.get("aliases") or []), "medium",
                     dep.get("version"), ", ".join(fixes) or None,
                     (v.get("description") or "").split("\n")[0][:120], None,
                     f"Advisory {v.get('id') or 'unknown'}; severity is not reported by pip-audit.")

def govulncheck(docs):
    osvs, found, module_scan = {}, {}, False
    for d in docs:
        if not isinstance(d, dict):
            continue
        if isinstance(d.get("config"), dict) and d["config"].get("scan_level") == "module":
            module_scan = True
        if isinstance(d.get("osv"), dict):
            osvs[d["osv"].get("id")] = d["osv"]
        f = d.get("finding")
        if isinstance(f, dict) and f.get("osv"):
            trace = f.get("trace") or []
            mod = next((t.get("module") for t in trace if t.get("module")), None)
            ver = next((t.get("version") for t in trace if t.get("version")), None)
            # govulncheck reports three levels: a frame with a function means the code
            # calls the vulnerable symbol; a package only, that it imports it; a module
            # only, that it merely requires the module.
            level = 2 if any(t.get("function") for t in trace) else 1 if any(t.get("package") for t in trace) else 0
            prev = found.get((f["osv"], mod))
            if prev is None or level > prev[2]:
                found[(f["osv"], mod)] = (ver, f.get("fixed_version"), level)
    for (oid, mod), (ver, fixed, level) in sorted(found.items(), key=lambda x: (str(x[0][0]), str(x[0][1]))):
        o = osvs.get(oid) or {}
        how = ("called from this module's code", "imported but not called", "required but not imported")[2 - level]
        sev = "high" if level == 2 else "low" if level == 0 else "medium"
        if module_scan:
            # A module scan never looks at packages, so "only required" is not known:
            # the code may call the vulnerable symbol (#511).
            how = "the module is required; a module-level scan does not check whether the code calls it"
            sev = "medium"
        vuln("govulncheck", "go", mod or "unknown", advisory(oid, o.get("aliases") or []),
             sev,
             ver, fixed, o.get("summary") or "", f"https://pkg.go.dev/vuln/{oid}",
             f"Advisory {oid}; {how}.")

def osv_scanner(docs):
    for d in docs:
        if not isinstance(d, dict):
            raise Unrecognised("no scan report")
        results = d.get("results")
        if results is None:  # absent or null: a scan that found nothing
            results = []
        if not isinstance(results, list):
            raise Unrecognised("no scan report")
        for res in results:
            for p in res.get("packages") or []:
                pkg = p.get("package") or {}
                groups = p.get("groups") or []
                for v in p.get("vulnerabilities") or []:
                    s = (v.get("database_specific") or {}).get("severity")
                    if not s:
                        s = next((g.get("max_severity") for g in groups if v.get("id") in (g.get("ids") or [])), None)
                    vuln("osv-scanner", pkg.get("ecosystem"), pkg.get("name") or "unknown",
                         advisory(v.get("id"), v.get("aliases") or []), sev(s),
                         pkg.get("version"), None, v.get("summary") or "",
                         f"https://osv.dev/vulnerability/{v.get('id')}",
                         f"Advisory {v.get('id')}; source {(res.get('source') or {}).get('path') or 'unknown'}.")

MAPPERS = {"dependabot": dependabot, "code-scanning": code_scanning,
           "secret-scanning": secret_scanning, "npm-audit": lambda d: npm_like("npm-audit", d),
           "pnpm-audit": lambda d: npm_like("pnpm-audit", d), "cargo-audit": cargo_audit,
           "pip-audit": pip_audit, "govulncheck": govulncheck, "osv-scanner": osv_scanner}

for path in sorted(glob.glob(os.path.join(work, "*.json"))):
    src = os.path.basename(path)[:-len(".json")].split(".")[0]
    try:
        docs = documents(path)
    except ValueError:
        skip(src, "output is not JSON")
        continue
    if not docs:  # whitespace only: no report, so not a clean scan either
        skip(src, "no output")
        continue
    try:
        MAPPERS[src](docs)
    except Unrecognised as e:
        skip(src, str(e))
    except Exception as e:  # an unexpected shape must not lose the other sources
        skip(src, f"unexpected output ({type(e).__name__})")

for key in sorted(findings):
    print(json.dumps(findings[key], sort_keys=True))
PY
exit 0
