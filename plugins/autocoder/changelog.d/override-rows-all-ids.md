### Fixed

- Override rows take every id on the row. A consumer measured that `first A B C`
  registered only A, silently. `first` and `retry` now read every id up to an inline
  `# comment` (`#123` is the id 123), and `hold A B C` holds each id with no reason;
  `hold <id> <reason>` is unchanged apart from a trailing comment no longer joining
  the reason.
