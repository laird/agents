#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_worktree_issue.sh: worktree-issue.sh maps each swarm worktree to the
# issue its branch names and the command its worker should get after a reboot
# (#274, part of #271). Private temp repo with its own .autocoder.json
# (issueSource: file), so nothing reaches the real tracker.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/plugins/autocoder/scripts/worktree-issue.sh"
ISSUES_PY="$ROOT/plugins/autocoder/scripts/issues-file.py"

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
has()  { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1: '$2' not in: $3"; fi; }
hasnt(){ if printf '%s' "$3" | grep -qF -- "$2"; then fail "$1: unexpected '$2' in: $3"; else pass "$1"; fi; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
export ISSUE_SOURCE=file
unset AUTOCODER_AGENT

mkdir -p "$T/issues"/{open,working,blocked,closed}
for n in 1 2 3 6; do
  printf -- '---\nnumber: %s\ntitle: Issue %s\npriority: P2\nlabels: [bug]\nstatus: open\n---\nBody.\n' "$n" "$n" > "$T/issues/open/$(printf %03d "$n").md"
done
fi_() { ISSUE_DIR_PATH="$T/issues" python3 "$ISSUES_PY" "$@" >/dev/null; }
fi_ claim 1; fi_ claim 6; fi_ close 3
# Handed to a merge job: stays in working/ but no longer carries `working` (#474).
printf -- '---\nnumber: 9\ntitle: Issue 9\npriority: P2\nlabels: [bug]\nstatus: open\n---\nBody.\n' > "$T/issues/open/009.md"
fi_ claim 9; fi_ handoff 9

R="$T/proj"
git init -q "$R"
printf '{"issueSource":"file","issueDir":"%s"}\n' "$T/issues" > "$R/.autocoder.json"
git -C "$R" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
git -C "$R" worktree add -q -b feature/issue-1 "$R-wt-1"            # claimed
git -C "$R" worktree add -q -b feature/issue-2 "$R-wt-2"            # open, no claim
git -C "$R" worktree add -q -b enhancement/issue-3-auto "$R-wt-3"   # closed
git -C "$R" worktree add -q -b misc "$R-wt-4"                       # names no issue
git -C "$R" worktree add -q -b feature/issue-99 "$R-wt-5"           # backend has no such issue
git -C "$R" worktree add -q -b feature/issue-2b "$T/scratch"        # not <repo>-wt-*

OUT=$(bash "$SCRIPT" --project "$R-wt-2" 2>&1); RC=$?
[ "$RC" -eq 0 ] && pass "exits 0 (run from inside a worktree)" || fail "rc=$RC: $OUT"
TAB=$'\t'
has "claimed issue → fix-loop (the loop resumes the worktree's own claim and carries on)" "$R-wt-1${TAB}feature/issue-1${TAB}1${TAB}claimed${TAB}/autocoder:fix-loop" "$OUT"
has "open unclaimed issue still resumed → /autocoder:fix 2" "$R-wt-2${TAB}feature/issue-2${TAB}2${TAB}open${TAB}/autocoder:fix 2" "$OUT"
has "closed issue → fix-loop" "$R-wt-3${TAB}enhancement/issue-3-auto${TAB}3${TAB}closed${TAB}/autocoder:fix-loop" "$OUT"
has "branch naming no issue → fix-loop" "$R-wt-4${TAB}misc${TAB}-${TAB}none${TAB}/autocoder:fix-loop" "$OUT"
has "unanswerable issue still resumed" "$R-wt-5${TAB}feature/issue-99${TAB}99${TAB}unknown${TAB}/autocoder:fix 99" "$OUT"
hasnt "scratch worktree not listed" "$T/scratch" "$OUT"
hasnt "main checkout not listed" "$R${TAB}" "$OUT"

OUT=$(AUTOCODER_AGENT=gemini bash "$SCRIPT" --project "$R")
has "non-claude agent gets bare names" "${TAB}/fix 2" "$OUT"

OUT=$(AUTOCODER_AGENT=grok bash "$SCRIPT" --project "$R")
has "grok claimed worktree gets bare /fix-loop" "${TAB}claimed${TAB}/fix-loop" "$OUT"
has "grok open issue gets bare /fix N" "${TAB}open${TAB}/fix 2" "$OUT"
hasnt "grok does not use the autocoder: prefix" "/autocoder:" "$OUT"

OUT=$(bash "$SCRIPT" --project "$R" --orphan-claims)
has "claim with no worktree on its branch is an orphan" "6${TAB}-" "$OUT"
hasnt "claim whose worktree exists is not an orphan" "1${TAB}" "$OUT"
hasnt "handed-off issue (merging, no working label) is not a claim" "9${TAB}" "$OUT"

# Shared trackers: only this host's claims on a vanished worktree are orphans.
mj() { printf '{"comments":[%s]}' "$1"; }
cm() { printf '{"body":"🔒 claim %s 1700000000000 start=1 wt=%s"}' "$1" "$2"; }
mo() { printf '%s' "$1" | AUTOCODER_HOST_ID=hostA bash "$SCRIPT" --marker-orphan; }
OUT=$(mo "$(mj "$(cm hostA-123 "$T/gone-wt")")")
[ "$OUT" = "$T/gone-wt" ] && pass "this host, worktree gone → orphan" || fail "got '$OUT'"
OUT=$(mo "$(mj "$(cm hostA-123 "$R-wt-1")")")
[ -z "$OUT" ] && pass "this host, worktree still there → not an orphan" || fail "got '$OUT'"
OUT=$(mo "$(mj "$(cm hostB-123 "$T/gone-wt")")")
[ -z "$OUT" ] && pass "another host's claim → never an orphan" || fail "got '$OUT'"
OUT=$(mo "$(mj "$(cm hostA-1 "$T/gone-wt"),$(cm hostB-2 "$T/gone-wt")")")
[ -z "$OUT" ] && pass "newest marker decides (re-claimed elsewhere)" || fail "got '$OUT'"
OUT=$(mo "$(mj '{"body":"🔒 claim hostA-5 1700000000000"}')")
[ -z "$OUT" ] && pass "marker without wt= → not an orphan" || fail "got '$OUT'"
OUT=$(mo "$(mj "$(cm hostAB-5 "$T/gone-wt")")")
[ -z "$OUT" ] && pass "host name must match exactly" || fail "got '$OUT'"

OUT=$(mo "$(mj "$(cm hostB-1 "$T/live-elsewhere"),$(cm hostA-2 "$T/gone-wt")")")
[ -z "$OUT" ] && pass "race: earlier winner on another host, later loser here → not an orphan" || fail "got '$OUT'"
OUT=$(mo "$(mj "$(cm hostB-1 "$T/x"),{\"body\":\"🔓 **Releasing claim**\"},$(cm hostA-2 "$T/gone-wt")")")
[ "$OUT" = "$T/gone-wt" ] && pass "release then re-claim here: only claims since the 🔓 count" || fail "got '$OUT'"
OUT=$(mo "$(mj '{"body":"🔒 claim my-custom-id 1700000000000 wt=/nonexistent"}')")
[ -z "$OUT" ] && pass "AUTOCODER_WORKER_ID-style id is never this host's" || fail "got '$OUT'"

# GitHub orphan scan end to end, through the real issues-gh.sh filter (#474). The
# claimable queue drops every `working` issue, so listing claims as `--state open
# --label working` always came back empty and no orphan was ever found.
G="$T/ghproj"
git init -q "$G"
printf '{"issueSource":"github"}\n' > "$G/.autocoder.json"
git -C "$G" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
mkdir -p "$T/ghbin"
cat > "$T/ghbin/gh" <<STUB
#!/bin/bash
case "\$1 \$2" in
  "issue list") cat <<'JSON'
[{"number":7,"title":"t7","body":"","labels":[{"name":"working"}],"state":"OPEN"},
 {"number":8,"title":"t8","body":"","labels":[{"name":"P2"}],"state":"OPEN"}]
JSON
  ;;
  "issue view") printf '{"number":%s,"state":"OPEN","labels":[{"name":"working"}],"comments":[{"body":"🔒 claim hostA-1 1700000000000 start=1 wt=$T/gone-gh-wt"}]}\n' "\$3" ;;
  *) echo "unhandled gh: \$*" >&2; exit 1 ;;
esac
STUB
chmod +x "$T/ghbin/gh"
OUT=$(cd "$G" && BASH_ENV="" PATH="$T/ghbin:$PATH" ISSUE_SOURCE=github AUTOCODER_HOST_ID=hostA \
  bash "$SCRIPT" --project "$G" --orphan-claims 2>&1); RC=$?
[ "$RC" -eq 0 ] && pass "github orphan scan exits 0" || fail "github orphan scan rc=$RC: $OUT"
has "github: working claim on a vanished worktree is an orphan" "7${TAB}$T/gone-gh-wt" "$OUT"
hasnt "github: an issue without working is not a claim" "8${TAB}" "$OUT"

OUT=$(bash "$SCRIPT" --project /nonexistent 2>&1); RC=$?
[ "$RC" -eq 1 ] && pass "outside a checkout exits 1" || fail "rc=$RC"
OUT=$(bash "$SCRIPT" --bogus 2>&1); RC=$?
[ "$RC" -eq 1 ] && pass "unknown argument exits 1" || fail "rc=$RC"

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
