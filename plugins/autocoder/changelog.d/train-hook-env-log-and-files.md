### Added

- Merge train hooks carry what they would otherwise parse from a log. The `attribute`
  hook gets `AUTOCODER_TRAIN_BRANCH`, `AUTOCODER_TRAIN_LOG` and
  `AUTOCODER_TRAIN_VERDICT_LINE` (the train, the kept gate log and the line the gate
  judged), and the `returned` hook gets `AUTOCODER_TRAIN_RETURN_FILES` (the failing
  test files, one per line, the same list the drop record stores). A consumer's
  attribution had to re-derive these from the log it was handed.
