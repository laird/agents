### Fixed

- `release-gate-claim.sh` and the resume check (`_worker_still_ours`) now treat a live worker's hand-written claim as another holder: a comment listed after the gate's own claim whose first line starts with "Claim", or that opens a line with `who:`, `branch:` or `acceptance:` (override with `AUTOCODER_CLAIM_COMMENT_PATTERN`), or a `feature/issue-<N>` branch on origin whose tip is newer than the gate's claim. The release is then record-only and prints whose claim it kept; before, only the machine `🔒 claim` marker counted and the release removed `working` from under the live worker.
