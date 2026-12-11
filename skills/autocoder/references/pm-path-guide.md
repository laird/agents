# Manager reference: initiating and guiding the PM path

The manager uses this only when nlyu-pm (PM Toolkit) is installed: an `nlyu-pm:*` skill
is in your available-skills list (the primary signal), or `needs-design-next-step.sh
--installed` succeeds (the plugin caches, or the `AUTOCODER_NLYU_PM=on|off` override). When it fails, none of this applies: do not mention nlyu-pm or its stages, do not
offer or advertise installing it, give `needs-design` issues the plain `/brainstorm-issue
<N>` next step, and take new ideas through brainstorming and `/record-issue` as before.

The manager does not replace the person. It initiates the product-definition discussion
and guides it; the person makes every decision.

## When to initiate

Only in an interactive manager session with a person answering. Unattended workers (and a
manager running with `AUTOCODER_UNATTENDED=1` or `--non-interactive`) never initiate it:
workers park the issue `needs-design`, and the manager picks it up when a person is there.

- **A `needs-design` issue is reported** (the resume brief, a worker parking one during
  monitoring, a blocked-issue summary): print `needs-design-next-step.sh --guide <N>` and
  ask it as a question.
- **The person brings a new feature or product idea and no issue exists yet**: before
  filing anything, print `needs-design-next-step.sh --guide-idea` and ask it. If the person
  agrees, record one parent issue with `/record-issue`, label it `needs-design`, and guide
  the stages on it.
- **The person asks what to do next, and design work is what blocks progress** (no
  claimable work, or the top items wait on `needs-design`): name those issues with
  `--guide <N>` and offer to start on the highest-priority one.

One offer per issue per session. If the person declines, drop it for that issue for the
rest of the session, do not raise it again, and offer the brainstorm path instead
(`/brainstorm-issue <N>`, or brainstorming then `/record-issue` for a new idea).

## How to guide each stage

The manager offers to run each stage and runs it only on the person's explicit yes. For
each stage:

1. **Offer and explain.** Say what the stage produces and why it matters for this issue
   (scout: an evidence-backed choice of problem; prototype: one clickable flow to test the
   experience; PRD: requirements and acceptance criteria engineers can build from), then
   ask: "Shall I run scout now?" (or prototype, or the PRD).
2. **On an explicit yes, invoke it** with the `Skill` tool (`nlyu-pm:<stage>`; in Codex,
   `$<stage>`). The person's yes for this stage comes first: never invoke a stage without
   one. Follow the skill's own check-ins and every decision it leaves to the person.
   Never skip one of its decision points. Older nlyu-pm versions mark their skills
   `disable-model-invocation`, so the skill is missing from your list or the call is
   refused: then say once that this version needs the person to type the command
   (`/nlyu-pm:scout`, `/nlyu-pm:prototype`, `/nlyu-pm:prd`; Codex `$scout` and so on), ask
   them to type it, and carry on that way for the rest of the session. Do not work around it.
3. **Afterwards, read the artifact and summarise it** (`outputs/01-discovery.md`,
   `outputs/02-prototype.md`, `outputs/03-prd.md`, or `pm-outputs/`), comment its path and
   status on the issue, and raise the questions and decisions it surfaced.
4. **Ask for the decision**: propose the next stage, or, once the PRD is approved,
   propose moving to the implementation-issue breakdown in `/brainstorm-issue` Step 5.

The person decides: whether to start, which stage, the opportunity scout presents, PRD
approval, and the final issue list. Never advance a stage, treat a PRD as approved, or file
an issue without the person's explicit agreement. The rest of the discussion (recording
artifacts, the breakdown into implementation issues) follows the `/brainstorm-issue` PM
path.
