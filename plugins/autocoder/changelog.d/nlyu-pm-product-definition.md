### Added

- `/brainstorm-issue` offers the optional nlyu-pm (PM Toolkit) plugin's
  product-definition path on a feature or `needs-design` issue, in place of
  brainstorming, when it is installed and a person is answering: it asks
  whether to run scout, then build a prototype, then write the PRD, records each
  stage's files on the issue, and turns the approved PRD's requirements and
  acceptance criteria into implementation issues (shown to the person first)
  through the existing decomposition path. The optional-skills prelude (now v4)
  gives nlyu-pm precedence for product and feature definition, says how to tell
  it is installed (its skills are user-invoked commands the agent cannot start),
  and bars it from unattended runs; `/fix` leaves such issues `needs-design`.
  Without nlyu-pm nothing changes and no install tip is shown. See
  `docs/NLYU-PM.md`.
- Every `needs-design` surface names the next step from one shared helper,
  `needs-design-next-step.sh`: the nlyu-pm stage that fits the issue
  (`nlyu-pm:scout`, `nlyu-pm:prototype` or `nlyu-pm:prd`) plus the
  `/brainstorm-issue` path that runs it when nlyu-pm is installed, otherwise
  `/brainstorm-issue <N>`. The comment posted when an issue is parked as
  `needs-design`, `/list-needs-design`, `/review-blocked`, `/brainstorm-issue`
  and `/autocoder-help` all print it; workers only print it for the manager.
