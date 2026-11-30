# Propose Fix

Propose ONE harness change for one finding, and keep it only when the evaluations it was
written against and the held-out ones both improve (#395). The finding comes from
`/analyze-traces`, the cases from `/author-evals`, and the verdict from `eval-decide.py`; this
command is the agent's part in between. One change at a time, so the evaluation attributes the
effect to it.

Run this in the project repository that holds the cases (`.autocoder/evals/`). The harness is
the plugin: a git checkout of the plugin repository, named by the second argument or
`AUTOCODER_HARNESS_REPO`. The worker under test loads the plugin from the proposal worktree with
`claude --plugin-dir`, so the installed plugin is never changed by a proposal.

## Usage

```bash
/propose-fix conflict-escalated-early                 # finding id; harness from AUTOCODER_HARNESS_REPO
/propose-fix gate-red-suite:tests/test_x.sh ~/src/plugin-checkout
/propose-fix reclaimed ~/src/plugin-checkout 3        # three repeats per case (default 2)
```

## Instructions

### 1. Resolve the scripts, the finding, the cases and the harness

```bash
# Resolve SCRIPT_DIR — see scripts/README.md#script-dir
SCRIPT_DIR=$(
  for d in "$(pwd)/.agent/scripts" \
           "$(pwd)/plugins/autocoder/scripts" \
           "$(pwd)/.claude-plugin/plugins/autocoder/scripts"; do
    if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; exit 0; fi
  done
  # Fallback: the installed plugin. Only <ver>/scripts is a complete tree;
  # <ver>/skills/autocoder/scripts is a subset that sorts after it (#142).
  # Rank by the <ver> directory alone, not the whole path: with two marketplaces
  # in the cache, a whole-path sort lets the marketplace name decide (#201).
  found=$(
  find "$HOME/.claude/plugins/cache" -type d -name "scripts" -path "*/autocoder/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
  )
  if [ -n "$found" ]; then echo "$found"; exit 0; fi
  # Grok installs to ~/.grok/installed-plugins/<name>-<hash>/. The hash is in
  # the directory name, so the Claude cache glob */autocoder/* does not match.
  find "$HOME/.grok/installed-plugins" -type d -name "scripts" -path "*/autocoder-*/*" -not -path "*/skills/*" 2>/dev/null \
    | while read -r d; do if [ -f "$d/issue-fns.sh" ] && [ -f "$d/fix-loop-gate.sh" ]; then echo "$d"; fi; done \
    | awk -F/ '{print $(NF-1) "\t" $0}' | sort -V -t$'\t' -k1,1 | tail -1 | cut -f2-
)
if [ ! -f "${SCRIPT_DIR}/issue-fns.sh" ]; then
  echo "autocoder: cannot locate issue-fns.sh (resolved SCRIPT_DIR='${SCRIPT_DIR}')" >&2
  exit 1
fi
FINDING=""                                   # the first argument: <classifier-id>[:<key>]
HARNESS="${2:-${AUTOCODER_HARNESS_REPO:-}}"  # a git checkout of the plugin repository
REPEAT="${3:-2}"
CASES="${AUTOCODER_EVAL_CASES:-$(pwd)/.autocoder/evals}"
T_READ=$(date +%s)                           # the proposal's own time starts here (#441)

[ -d "$HARNESS/plugins/autocoder" ] || { echo "propose-fix: $HARNESS is not a checkout of the plugin repository (set AUTOCODER_HARNESS_REPO)" >&2; exit 1; }
SPEC="$HARNESS/plugins/autocoder/BEHAVIOR.md"
DEV_CASES=$(python3 "$SCRIPT_DIR/eval-author.py" list --cases "$CASES" --split dev | grep -F "$FINDING" || true)
[ -n "$DEV_CASES" ] || { echo "propose-fix: no dev case for finding '$FINDING'; run /author-evals first" >&2; exit 1; }
echo "$DEV_CASES"
```

Then read, in this order, and nothing else: the finding's entry in the latest analyst report
(`analyze-traces.py --json`, or re-run it), the rules it cites in `$SPEC`, the dev cases listed
above (their `task.md`, `seed/` and `case.json`), and the harness surface the finding names (a
command file section, a script, a prompt) in `$HARNESS`.

The finding's `attempts` list is every change already judged against it (#439), oldest first:
the verdict, its reason, and for a reject the archived `patch`. Read each rejected patch and its
reason before you design. Do not propose a change an earlier attempt already made and lost; if
the evidence still points at the same surface, say what differs this time. Its `traces` are the
kept dev roots only, and a reason that concerned the held-out cases reads only "held-out result":
the full row stays in `eval-decisions.jsonl`, which you do not open.

### 2. Make the proposal worktree, without the held-out cases

```bash
STAMP=$(date +%Y%m%d-%H%M%S)
CMP=$(python3 -c 'import uuid; print(uuid.uuid4())')
WT="${TMPDIR:-/tmp}/propose-${STAMP}"
git -C "$HARNESS" worktree add -q "$WT" -b "fix/${FINDING%%:*}-${STAMP}" HEAD
BEFORE=$(git -C "$WT" rev-parse HEAD)
READ_S=$(( $(date +%s) - ${T_READ:?run step 1 first} ))           # steps 1-2 count toward the proposal, step 3 does not
WORKER="claude -p --plugin-dir $WT/plugins/autocoder --output-format stream-json --verbose \"/autocoder:fix {issue}\""
```

The held-out cases live in this project's `.autocoder/evals/heldout/`. Do not open, list or
read anything under it, in this session or a later one. The runner reads it in step 5 and
reports counts only.

### 3. Baseline: the dev cases on the harness as it is

```bash
AUTOCODER_HARNESS_SHA="$BEFORE" python3 "$SCRIPT_DIR/eval-run.py" \
  --cases "$CASES" --split dev --case $(echo "$DEV_CASES" | awk '{print $1}') \
  --repeat "$REPEAT" --worker "$WORKER" --spec "$SPEC" --comparison "$CMP"
```

Do not `git checkout "$BEFORE"` here. The worktree is already on `fix/…` at that commit, and
checking out the sha detaches HEAD. Step 4 would then commit off the branch, and the branch
would stay at the baseline.

Each run is one headless fix session and costs what one costs. Record the summary line. If
every dev case already passes every repeat, stop: there is nothing for a change to improve, and
the finding needs a sharper case (`/author-evals`), not a harness change.

### 4. Propose ONE change

Start the clock again before you edit anything:

```bash
T_CHANGE=$(date +%s)
```

In `$WT`, change one thing at the surface the finding names: a protocol step's wording or order,
a script's behaviour, a prompt. Keep the plugin's rules: edit a command under
`plugins/autocoder/commands/` and its `.agent/workflows/` copy together; edit scripts under
`plugins/autocoder/scripts/` then run the repository's script packager (CLAUDE.md names it); add or adjust
the unit test that pins the new behaviour; never bump a version. Run the plugin's own suite for
what you touched. Then commit, staging only the files you changed:

```bash
git -C "$WT" add <the files you changed>
git -C "$WT" commit -m "<what changed and why, naming the finding and the rules>"
AFTER=$(git -C "$WT" rev-parse HEAD)
PROPOSAL_ELAPSED=$(( ${READ_S:?run step 2 first} + $(date +%s) - ${T_CHANGE:?set T_CHANGE before the edit} ))
```

Do not make a second change before the first is judged. If you believe two changes are needed,
make the one the evidence supports most and let the verdict decide.

### 5. Measure: dev again, then the held-out cases, both shas

```bash
# Branch name, not the sha: checking out a sha detaches HEAD.
git -C "$WT" checkout -q "fix/${FINDING%%:*}-${STAMP}"
AUTOCODER_HARNESS_SHA="$AFTER" python3 "$SCRIPT_DIR/eval-run.py" \
  --cases "$CASES" --split dev --case $(echo "$DEV_CASES" | awk '{print $1}') \
  --repeat "$REPEAT" --worker "$WORKER" --spec "$SPEC" --comparison "$CMP"

# The held-out cases: the runner reads them, you read the counts.
for SHA in "$BEFORE" "$AFTER"; do
  git -C "$WT" checkout -q "$SHA"
  AUTOCODER_HARNESS_SHA="$SHA" python3 "$SCRIPT_DIR/eval-run.py" \
    --cases "$CASES" --split heldout --repeat "$REPEAT" --worker "$WORKER" --spec "$SPEC" --comparison "$CMP" --json \
    | jq -c 'del(.rows) + {sha: "'"$SHA"'"}'
done
git -C "$WT" checkout -q "fix/${FINDING%%:*}-${STAMP}"
```

The held-out loop checks out shas, which detaches HEAD. The last command returns to the feature
branch. Do not commit or amend until that command has run. The dev command checks out the
branch name, not `$AFTER`: the worker loads `--plugin-dir $WT`, so the label is not the tree.

The first pass, and any pass under a new `CMP`, runs held-out on both shas. A same-id refine
must not run `$BEFORE` again: those rows stay in the comparison, and a second run makes the
held-out counts `2*REPEAT` against the candidate's `REPEAT`, which is inconclusive. On that
refine, run the dev command above and the held-out loop with `SHA` set to `$AFTER` only, then
check the feature branch back out.

A held-out run's kept roots hold the failing traces; do not open them. If a dev case's kept root
is needed to understand a failure, that one is yours to read.

### 6. The verdict

```bash
python3 "$SCRIPT_DIR/eval-decide.py" --finding "$FINDING" --before "$BEFORE" --after "$AFTER" --min-runs "$REPEAT" --comparison "$CMP" \
  --harness "$WT" \
  --proposal-elapsed "$PROPOSAL_ELAPSED" ${PROPOSAL_COST:+--proposal-cost "$PROPOSAL_COST"} \
  ${PROPOSAL_TOKENS:+--proposal-tokens "$PROPOSAL_TOKENS"} ${PROPOSAL_TOOL_CALLS:+--proposal-tool-calls "$PROPOSAL_TOOL_CALLS"}
VERDICT=$?
```

The decision row's `cost` (#441) keeps what the proposal spent next to the verdict: each side's
runs (cost, tokens, tool calls, elapsed, from the result rows) and the proposal itself. Set
`PROPOSAL_COST`, `PROPOSAL_TOKENS` and `PROPOSAL_TOOL_CALLS` to what this session spent on steps
1, 2 and 4, as plain numbers (`0.42`, not `$0.42`), only when your runtime reports those figures; otherwise leave them unset, and the row
records them as not measured rather than 0. Never estimate one. On a refine, add the amend's
time to `PROPOSAL_ELAPSED` (and its spend to the others) before running this again. The totals
print on stderr below the verdict; cost never changes the verdict.

- **accept (exit 0):** confirm it on the confirmation suite first (step 6b), then push the
  branch and open the plugin's pull request. The body carries the finding, the rules, the one
  change, the decision row `eval-decide.py --json` printed, with the dev and held-out pass counts
  before and after, and the confirmation row with its suite version. Generic words only: no project, client or
  person names, since the plugin ships to every repository.
- **reject (exit 1):** run the analyst on the dev runs' traces (`analyze-traces.py --traces
  <kept root>/traces.jsonl` for each kept dev root) and read what the fixed harness did instead.
  You may refine the change ONCE: amend in `$WT` while it is on the feature branch, take the new
  sha as `AFTER`, keep the same `CMP`, and repeat only the `$AFTER` measurements in step 5
  (dev on the branch, held-out for `$AFTER` only), then check the feature branch out again.
  Do not run `$BEFORE` again, and do not return to step 4. A second reject ends the
  proposal: leave the branch unpushed, and name both decision rows in your summary. Each
  reject's row in `eval-decisions.jsonl` already keeps the candidate sha, its patch (archived
  from `$WT` by `--harness`, so removing the worktree loses nothing), the comparison id, the
  reason, and the result rows and traces it was judged on; the analyst lists them under the
  finding's `attempts`, so the next attempt starts from them.
- **inconclusive (exit 3):** say the reason, and do not treat it as a pass.
  - `no <split> case was run`: that split has no rows yet, so the first run does not pool.
    Author a case if none exists. For dev, check `$BEFORE` out, run the step 3 eval line, check
    the feature branch out, then run the step 5 dev command for `$AFTER`. For held-out, run the
    loop on both shas (it returns to the feature branch). Same `CMP`. Do not re-run a split that
    already has rows. Do not commit while HEAD is detached.
  - `fewer than N runs`: one side is short a case, or has zero rows for a case the other side
    ran. Do not top that up under the same `CMP`. Rows are append-only, the manifest is the whole
    selection, and a count other than the planned repeat is inconclusive again. Mint a new `CMP`
    and measure both shas from scratch, as the next bullet says.
  - The case set, grader, worker, timeout, or `REPEAT` must change, or a side is short: mint a
    new `CMP`. Check `$BEFORE` out, run the step 3 eval line, check the feature branch out, then
    run step 5 as a first pass over both shas, then step 6. Do not return to step 4, and do not
    commit while detached. The "do not run `$BEFORE` again" rule does not apply to a new id.
    The old rows share the harness sha, so the same `CMP` would pool them and the settings
    would disagree.
  - A refine after an amend, same `REPEAT` and same cases: keep the same `CMP` and re-run only
    the `$AFTER` commands. The new after sha drops the replaced candidate rows. The baseline rows
    stay; do not append them again.

### 6b. Confirm an accepted change on the confirmation suite

The dev and held-out cases decided; the confirmation suite (#438) checks that the decision holds
on cases from a later window or another repository. It lives outside this repository
(`AUTOCODER_EVAL_CONFIRM`, else `$XDG_STATE_HOME/autocoder/eval-confirm`). Do not open, list or
read it, and never copy it into `$WT`. Run it only after an accept, on both shas:

```bash
RUN_RC=0
for SHA in "$BEFORE" "$AFTER"; do
  git -C "$WT" checkout -q "$SHA"
  AUTOCODER_HARNESS_SHA="$SHA" python3 "$SCRIPT_DIR/eval-run.py" --cases "$CASES" --split confirm --workspace "$WT" \
    --repeat "$REPEAT" --worker "$WORKER" --spec "$SPEC" --comparison "$CMP" --json | jq -c 'del(.rows) + {sha: "'"$SHA"'"}'
  RC=${PIPESTATUS[0]}; [ "$RC" -eq 0 ] || { RUN_RC=$RC; break; }
done
git -C "$WT" checkout -q "fix/${FINDING%%:*}-${STAMP}"
[ "$RUN_RC" -eq 0 ] || { echo "propose-fix: the confirm run refused (exit $RUN_RC); not confirming" >&2; exit 1; }
python3 "$SCRIPT_DIR/eval-confirm.py" --finding "$FINDING" --before "$BEFORE" --after "$AFTER" --min-runs "$REPEAT" --comparison "$CMP"
CONFIRMED=$?
```

A non-zero `eval-run.py` exit stops the step before any verdict. Exit 2 means the suite, the
spec or the grading scripts are inside `$WT`, or a confirm case is malformed (its stderr names
which): stop, do not push, and report it, because a proposer that can edit its grader cannot be
confirmed. No confirm
case on disk prints `No cases to run.` and the verdict is `inconclusive no confirm run before`;
open the pull request anyway and say that the change is unconfirmed.

- **confirmed (exit 0):** open the pull request.
- **not-confirmed (exit 1):** do not push. The selection decision stays `accept` in its ledger;
  report both rows. Do not refine against the confirmation suite: that would make it a third
  selection set.
- **inconclusive (exit 3):** open the pull request and put the reason in its body.

### 7. Report and clean up

Print: the finding, the change in one sentence with the files, the baseline and after summaries
for dev, the held-out counts for both shas, what each side's runs and the proposal spent (the
`spent:` lines eval-decide printed, a figure not measured said so), the verdict with its reason, and the pull request
URL when accepted. Then remove the worktree unless the proposal was accepted and its branch is
still needed. When the pull request of an accepted change merges, and again when a harness version
that carries it goes live, record it, so the week page can follow the change to the failure it
targets (#440):

```bash
python3 "$SCRIPT_DIR/eval-track.py" merged --after "$AFTER" --pr "<pull request>" --sha "<merged commit>" --finding "$FINDING"
python3 "$SCRIPT_DIR/eval-track.py" deployed --sha "<harness commit now running>" --version "<version>"
```

To remove the worktree:

```bash
git -C "$HARNESS" worktree remove --force "$WT"
```

## Settings

| Setting | Default |
|---|---|
| Harness checkout | second argument, else `AUTOCODER_HARNESS_REPO` |
| Cases | `AUTOCODER_EVAL_CASES`, else `.autocoder/evals` under this repository |
| Repeats per case | third argument, else 2 (also `eval-decide.py --min-runs`) |
| Results and decisions | `${AUTOCODER_EVAL_RESULTS:-$XDG_STATE_HOME/autocoder/eval-results.jsonl}`, `${AUTOCODER_EVAL_DECISIONS:-$XDG_STATE_HOME/autocoder/eval-decisions.jsonl}` |
| Rejected candidates' patches | `${AUTOCODER_EVAL_ARCHIVE:-$XDG_STATE_HOME/autocoder/eval-rejected}` |
| Proposal cost (`eval-decide.py --proposal-*`) | elapsed always; `PROPOSAL_COST`, `PROPOSAL_TOKENS`, `PROPOSAL_TOOL_CALLS` when the runtime reports them, else recorded as not measured |
| Merges and deployments of accepted changes | `${AUTOCODER_HARNESS_TRACK:-$XDG_STATE_HOME/autocoder/harness-track.jsonl}` |
| Confirmation suite, results and verdicts | `${AUTOCODER_EVAL_CONFIRM:-$XDG_STATE_HOME/autocoder/eval-confirm}`, `…/eval-confirm-results.jsonl`, `…/eval-confirmations.jsonl` |

The accept rule and the week page that counts these decisions: `scripts/README-measurement-tooling.md`
and `docs/specs/2026-11-25-failure-traces-design.md`.
