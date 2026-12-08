### Added

- Merge train hooks carry the cycle id and a returned member has a hook. The cycle
  record gains an `id`, passed to the `attribute`, `landed` and `redBase` hooks as
  `AUTOCODER_TRAIN_CYCLE`, and a new `hooks.returned` runs once per member returned
  to its owner (cause, reason and kept gate log in its environment). A consumer
  measured that its close-out could not pair a landing or a return with the cycle
  that made it, and that nothing ran for a train that returned a member instead of
  landing.
