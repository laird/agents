### Added

- `/brainstorm-issue` offers the optional nlyu-pm (PM Toolkit) plugin's
  product-definition path on a feature or `needs-design` issue, in place of
  brainstorming, when it is installed and a person is answering: it asks
  whether to run scout, then build a prototype, then write the PRD, records each
  stage's files on the issue, and turns the approved PRD's requirements and
  acceptance criteria into implementation issues (shown to the person first)
  through the existing decomposition path. The optional-skills prelude (now v4)
  gives nlyu-pm precedence for product and feature definition, says how to tell
  it is installed (an nlyu-pm skill in the available-skills list, or the plugin
  caches), runs a stage only on the person's explicit yes,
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
- The manager initiates and guides product definition when nlyu-pm is
  installed and a person is answering: on a reported `needs-design` issue
  (`/manager-resume`, `/monitor-workers`, the handoff's blocked list), on a new
  feature idea before any issue is filed, and when design blocks "what next".
  It offers each stage ("Shall I run scout now?"), invokes the skill only on
  an explicit yes, summarises the result and asks each decision; one offer per
  issue per session. With an older nlyu-pm whose skills are not invocable, it
  says once that the person types `/nlyu-pm:<stage>` and carries on that way. The shared rule is `references/pm-path-guide.md`. Without nlyu-pm
  the manager never mentions it and behaves as before.
