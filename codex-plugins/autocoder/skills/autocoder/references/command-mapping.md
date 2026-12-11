# Command Mapping

| Claude plugin command | Codex handling |
|---|---|
| `/fix` | Run the core autocoder workflow against a specific issue or the highest-priority queue item |
| `/fix-loop` | Re-run the core workflow continuously with explicit shell/session control |
| `/monitor-workers` | Inspect worker sessions, stale locks, and dispatch opportunities for parallel work |
| `/monitor-loop` | Re-run worker monitoring continuously with explicit shell/session control |
| `/stop-loop` | Stop the active shell/session loop |
| `/review-blocked` | Review blocked issues by priority and recommend approve / reject / clarify actions |
| `/full-regression-test` | Run `bash plugins/autocoder/scripts/regression-test.sh` and file issues for failures |
| `/improve-test-coverage` | Analyze current coverage and add tests without regressing the suite |
| `/spot-check` | List closed `spot-check` issues (`--state all`), review each landed commit, and record ok / follow-up / revert |
| `/list-proposals` | Query open proposal issues and summarize status |
| `/approve-proposal` | Remove the `proposal` label after validating the request |
| `/list-needs-design` | Query issues with `needs-design` |
| `/list-needs-feedback` | Query issues with feedback-related blocking labels |
| `/brainstorm-issue` | Produce implementation options and recommended direction for one issue; on a feature issue with `nlyu-pm` installed and a person present, offer `$scout` → `$prototype` → `$prd` in place of brainstorming and file the approved PRD's requirements as implementation issues |
| `/retro` | Follow `plugins/autocoder/commands/retro.md`: analyze the history log, git log and tracker, and write `IMPROVEMENTS.md` |
| `/retro-apply` | Follow `plugins/autocoder/commands/retro-apply.md` (shared with modernize) to apply the approved `IMPROVEMENTS.md` recommendations |
| `/set-issue-source` | Switch issue backend (file or GitHub) |
| `/record-issue` | Create a new issue in the configured backend |
| `/list-issues` | List issues in the current backend |
| `/update-issue` | Update an existing issue |
| `/close-issue` | Close an issue |
| `/install` | Use repo scripts and local configuration setup steps as needed |
| `/autocoder-help` | Summarize the workflow and available operating modes |
