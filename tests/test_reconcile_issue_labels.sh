#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
source "$(dirname "${BASH_SOURCE[0]}")/lib/file-time.sh"  # #694: touch_at / touch_ago, portable file times
# tests/test_reconcile_issue_labels.sh — reconcile-issue-labels.sh (#79) removes
# `awaiting-integration` from an open issue nothing is waiting on any more (no open
# PR, no merge job, nothing landed), keeps it everywhere else, changes nothing in a
# dry run (the default), and changes nothing when a source cannot be read.
# Hermetic: a fake issues-gh.sh over JSON files, a fake `gh` for `pr list`, and a
# scratch origin; the real tracker is never touched.

PASS=0; FAIL=0
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)/plugins/autocoder/scripts"
assert_eq() {
  if [ "$2" = "$3" ]; then echo "PASS: $1"; PASS=$((PASS + 1))
  else echo "FAIL: $1 — want '$2', got '$3'"; FAIL=$((FAIL + 1)); fi
}
assert_has() {
  if printf '%s' "$3" | grep -qF -- "$2"; then echo "PASS: $1"; PASS=$((PASS + 1))
  else echo "FAIL: $1 — '$2' not in: $3"; FAIL=$((FAIL + 1)); fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export ISSUE_SOURCE=github
unset INTEGRATION_BRANCH   # a worker shell may export it; the tests pick the branch themselves
export FAKE_GH_DIR="$TMP/issues"
export AUTOCODER_TMP="$TMP/merge-state"
export FAKE_PRS="$TMP/prs.json"
mkdir -p "$FAKE_GH_DIR" "$AUTOCODER_TMP"

# Scripts dir with a fake issues-gh.sh: issues are JSON files.
S="$TMP/scripts"
mkdir -p "$S"
cp "$SCRIPT_DIR"/{reconcile-issue-labels.sh,issue-fns.sh,issue-config.sh,issue-deps.sh,repo-id-fns.sh} "$S/"
cat > "$S/issues-gh.sh" <<'EOF'
#!/bin/bash
verb="$1"; shift
VERB="$verb" python3 - "$@" <<'PY'
import glob, json, os, sys
store = os.environ["FAKE_GH_DIR"]
verb, args = os.environ["VERB"], sys.argv[1:]
path = lambda n: os.path.join(store, f"{n}.json")
load = lambda n: json.load(open(path(n)))
def save(i): json.dump(i, open(path(i["number"]), "w"))
def arg(flag): return args[args.index(flag) + 1] if flag in args else None
if os.path.exists(os.path.join(store, "FAIL_" + verb)):
    sys.exit(3)
if verb == "list":
    issues = [json.load(open(p)) for p in sorted(glob.glob(f"{store}/*.json"))]
    # The real backend's `--state open` is the claimable queue: blocking labels are left out.
    if arg("--state") in (None, "open"):
        issues = [i for i in issues if i["state"] == "OPEN"
                  and not {l["name"] for l in i["labels"]} & {"awaiting-integration", "merging", "working"}]
    if arg("--label"):
        issues = [i for i in issues if any(l["name"] == arg("--label") for l in i["labels"])]
    print(json.dumps(issues))
elif verb == "get":
    print(json.dumps(load(args[0])))
elif verb == "comment":
    i = load(args[0]); i["comments"].append({"body": arg("--body")}); save(i)
elif verb == "update":
    i = load(args[0]); rm = arg("--remove-label")
    i["labels"] = [l for l in i["labels"] if l["name"] != rm]; save(i)
else:
    sys.exit(2)
PY
EOF
chmod +x "$S/issues-gh.sh"

# Fake gh: only `pr list`, answered from $FAKE_PRS; FAKE_GH_FAIL=1 fails it.
cat > "$TMP/gh" <<'EOF'
#!/bin/bash
[ "${FAKE_GH_FAIL:-}" = 1 ] && exit 1
[ "$1 $2" = "pr list" ] && { cat "$FAKE_PRS"; exit 0; }
echo "fake gh: unsupported $*" >&2; exit 1
EOF
chmod +x "$TMP/gh"
export AUTOCODER_GH="$TMP/gh"

# A clone whose origin has master with a "#14:" commit and a tip ref for #13.
git init -q --bare "$TMP/origin.git"
REPO="$TMP/repo"
git init -q -b master "$REPO"
cd "$REPO" || exit 1
gc() { git -c user.email=t@t -c user.name=t "$@"; }
gc commit -q --allow-empty -m init
gc commit -q --allow-empty -m "#14: landed work"
gc commit -q --allow-empty -m "#140: a different issue"
git remote add origin "$TMP/origin.git"
git push -q origin master
git push -q origin "HEAD:refs/autocoder/tips/master/$(git rev-parse HEAD)-13"
REPO_ID=$(bash -c "source '$S/repo-id-fns.sh'; autocoder_repo_id '$REPO'")

# add_issue <num> <state> <labels comma-separated> [comment]
add_issue() {
  python3 - "$@" > "$FAKE_GH_DIR/$1.json" <<'PY'
import json, sys
n, state, labels = int(sys.argv[1]), sys.argv[2], sys.argv[3]
comments = [{"body": c} for c in sys.argv[4:]]
print(json.dumps({"number": n, "title": f"Issue {n}", "body": "Body.", "state": state,
                  "labels": [{"name": l} for l in labels.split(",")], "comments": comments}))
PY
}
has_label() {
  python3 -c 'import json,sys; i=json.load(open(sys.argv[1])); print("yes" if any(l["name"]=="awaiting-integration" for l in i["labels"]) else "no")' \
    "$FAKE_GH_DIR/$1.json"
}
comments() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["comments"]))' "$FAKE_GH_DIR/$1.json"; }

AI=awaiting-integration
add_issue 10 OPEN "bug,$AI"                    # nothing waits on it: removed
add_issue 11 OPEN "bug,$AI"                    # open PR from feature/issue-11
add_issue 12 OPEN "bug,$AI"                    # open PR body "Closes #12"
add_issue 13 OPEN "bug,$AI"                    # tip ref …-13 on origin
add_issue 14 OPEN "bug,$AI"                    # "#14:" commit on origin/master
add_issue 15 OPEN "bug,$AI,merging"            # another label owns it
add_issue 16 OPEN "bug,$AI"                    # live merge job
add_issue 17 OPEN "bug,$AI"                    # dead job, no exit code
add_issue 18 OPEN "bug,$AI"                    # finished job: removed
add_issue 19 OPEN "bug,$AI" "🔀 **Pushed for review, not merged**: branch \`feature/issue-19\`"
add_issue 20 CLOSED "bug,$AI"                  # closed: not considered
add_issue 21 OPEN "bug,$AI"                    # only mentioned, PR for #210: removed
add_issue 22 OPEN "bug"                        # no label: not considered
add_issue 3 OPEN "bug,$AI"                     # tip ref is -13, not -3: removed
add_issue 4 OPEN "bug,$AI"                     # commit is "#140:", not "#4": removed
add_issue 23 OPEN "bug,$AI"                    # fresh run.sh, no pid, no exit: kept
add_issue 24 OPEN "bug,$AI"                    # hour-old run.sh left behind: removed

cat > "$FAKE_PRS" <<'EOF'
[{"number": 911, "title": "Some work", "body": "", "headRefName": "feature/issue-11"},
 {"number": 912, "title": "Docs", "body": "Tidy.\n\nCloses #12", "headRefName": "docs-tidy"},
 {"number": 913, "title": "Other", "body": "See #21 for background.", "headRefName": "feature/issue-210"}]
EOF

sleep 0 & DEAD=$!; wait "$DEAD"
echo "$$" > "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-16.pid"
echo "$DEAD" > "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-17.pid"
echo "$DEAD" > "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-18.pid"
echo 0 > "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-18.exit"
echo true > "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-23.run.sh"
echo true > "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-24.run.sh"
touch_ago 3600 "$AUTOCODER_TMP/autocoder-merge-${REPO_ID}-24.run.sh"

RUN() { bash "$S/reconcile-issue-labels.sh" --integration master "$@" 2>&1; }

# ── dry run (the default) ──
out=$(RUN); rc=$?
assert_eq "dry run exits 0" 0 "$rc"
assert_has "dry run reports #10" "#10 -awaiting-integration (no open PR, no merge job, nothing landed)" "$out"
assert_has "dry run reports #18" "#18 -awaiting-integration" "$out"
assert_has "dry run reports #21" "#21 -awaiting-integration" "$out"
assert_has "dry run says nothing changed" "Dry run: nothing changed" "$out"
for n in 10 18 21; do assert_eq "dry run keeps the label on #$n" yes "$(has_label $n)"; done
for n in 10 18 21; do assert_eq "dry run posts no comment on #$n" 0 "$(comments $n)"; done

# ── keep reasons ──
assert_has "#11 kept for its PR branch"     "#11 kept (open PR #911)" "$out"
assert_has "#12 kept for Closes #12"        "#12 kept (open PR #912)" "$out"
assert_has "#13 kept for its tip ref"       "#13 kept (landed as" "$out"
assert_has "#14 kept for its landed commit" "#14 kept (landed on master as" "$out"
assert_has "#15 kept while merging"         "#15 kept (labelled merging)" "$out"
assert_has "#16 kept for a live merge job"  "#16 kept (merge job running (pid $$))" "$out"
assert_has "#17 kept for a dead job with no exit code" "#17 kept (merge job ended with no recorded exit code" "$out"
assert_has "#23 kept while a run.sh has no exit code" "#23 kept (merge job starting with no pid yet" "$out"
assert_has "#24 loses the label to an old leftover run.sh" "#24 -awaiting-integration" "$out"
assert_has "#3 is not matched by the -13 tip ref" "#3 -awaiting-integration" "$out"
assert_has "#4 is not matched by the #140: commit" "#4 -awaiting-integration" "$out"
assert_has "#19 kept when pushed for review" "#19 kept (pushed for review without a pull request)" "$out"
assert_eq "a closed issue is not considered" "" "$(printf '%s\n' "$out" | grep '^#20 ')"
assert_eq "an unlabelled issue is not considered" "" "$(printf '%s\n' "$out" | grep '^#22 ')"

# ── an unreadable source changes nothing ──
out=$(FAKE_GH_FAIL=1 RUN --apply); rc=$?
assert_eq "unreadable PR list exits 1" 1 "$rc"
assert_has "unreadable PR list says so" "cannot list open pull requests; changing nothing" "$out"
assert_eq "unreadable PR list leaves #10 labelled" yes "$(has_label 10)"
touch "$FAKE_GH_DIR/FAIL_list"
out=$(RUN --apply); rc=$?
rm -f "$FAKE_GH_DIR/FAIL_list"
assert_eq "unreadable issue list exits 1" 1 "$rc"
assert_eq "unreadable issue list leaves #10 labelled" yes "$(has_label 10)"
out=$(bash "$S/reconcile-issue-labels.sh" --integration master --remote nowhere --apply 2>&1); rc=$?
assert_eq "unreadable remote exits 1" 1 "$rc"
assert_eq "unreadable remote leaves #10 labelled" yes "$(has_label 10)"

# A full page of open PRs may be truncated: nothing changes.
python3 -c 'import json; print(json.dumps([{"number": 5000 + i, "title": "x", "body": "", "headRefName": "b%d" % i} for i in range(1000)]))' > "$TMP/many.json"
out=$(FAKE_PRS="$TMP/many.json" RUN --apply); rc=$?
assert_eq "a possibly truncated PR list exits 1" 1 "$rc"
assert_has "a possibly truncated PR list says so" "may be truncated" "$out"
assert_eq "a possibly truncated PR list leaves #10 labelled" yes "$(has_label 10)"

# ── a non-GitHub backend has no PRs to observe ──
out=$(cd "$TMP" && ISSUE_SOURCE=file bash "$S/reconcile-issue-labels.sh" --integration master 2>&1); rc=$?
assert_eq "file backend exits 0" 0 "$rc"
assert_has "file backend says why" "has no pull requests to observe" "$out"

# ── the configured integration branch, not the remote's default ──
# #30 landed on develop (tip ref and commit there); master is origin's default branch.
git checkout -q -b develop
gc commit -q --allow-empty -m "#30: landed on develop"
git push -q origin develop
git push -q origin "HEAD:refs/autocoder/tips/develop/$(git rev-parse HEAD)-30"
git checkout -q master
git remote set-head origin master >/dev/null 2>&1 || git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master
add_issue 30 OPEN "bug,$AI"
out=$(bash "$S/reconcile-issue-labels.sh" 2>&1)
assert_has "with no config the remote default (master) is read" "#30 -awaiting-integration" "$out"
printf '# x\n\n### Integration Branch\n```\ndevelop\n```\n\n### Next\n' > CLAUDE.md
out=$(bash "$S/reconcile-issue-labels.sh" 2>&1)
assert_has "CLAUDE.md's Integration Branch is read" "#30 kept (landed as" "$out"
out=$(INTEGRATION_BRANCH=master bash "$S/reconcile-issue-labels.sh" 2>&1)
assert_has "INTEGRATION_BRANCH overrides CLAUDE.md" "#30 -awaiting-integration" "$out"
rm -f CLAUDE.md "$FAKE_GH_DIR/30.json"

# ── --apply ──
out=$(RUN --apply); rc=$?
assert_eq "--apply exits 0" 0 "$rc"
for n in 3 4 10 18 21 24; do
  assert_eq "--apply removes the label from #$n" no "$(has_label $n)"
  assert_eq "--apply comments on #$n" 1 "$(comments $n)"
done
for n in 11 12 13 14 15 16 17 19 20 23; do assert_eq "--apply keeps the label on #$n" yes "$(has_label $n)"; done
assert_eq "--apply prints no dry-run footer" "" "$(printf '%s\n' "$out" | grep 'Dry run')"

# ── consistent state: nothing to do ──
out=$(RUN --apply); rc=$?
assert_eq "a second run exits 0" 0 "$rc"
assert_eq "a second run changes nothing" "" "$(printf '%s\n' "$out" | grep -- '-awaiting-integration')"
assert_eq "a second run posts no new comment" 1 "$(comments 10)"

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
