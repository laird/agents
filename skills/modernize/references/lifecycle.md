# Lifecycle

## Standard Flow

1. Assess modernization viability and write `ASSESSMENT.md`.
2. Create `PLAN.md` with phases, risks, and resource allocation.
3. Execute the modernization with specialist coordination and gate checks. With autocoder installed, this files each phase as a tracked issue (`modernize-file-plan.sh`, chained by `Depends on:`), and the fix-loop swarm works them through autocoder's review, merge gate and spot-check. Without autocoder, the phases run in one session.
4. Run a retrospective and write improvement recommendations. It uses autocoder's retrospective data scoped to the `modernize` label (`/retro --label modernize`): one self-improvement loop for both plugins.
5. Apply approved improvements to the workflow itself.

## Specialist Roles

- Coordinator: orchestration, progress, escalation, gate ownership
- Security: vulnerability scanning and remediation
- Architect: ADRs and target-state decisions
- Coder: implementation and migration changes
- Tester: stage testing and validation
- Documentation: incremental documentation and release artifacts

## Execution Notes

- The quality gates are part of the product, not optional guidance. In a tracked run they are each phase issue's acceptance criteria.
- Phase 1 (security) and Phase 3 (dependencies) carry the `security` and `dependencies` labels, so the claim order runs them ahead of feature work.
- Prefer reusing existing protocol docs and scripts over duplicating detailed phase procedures in skill bodies.
- Replace Claude-specific slash-command language with direct task phrasing when executing the workflow.
