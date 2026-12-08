### Added

- The merge train keeps each gate's own log per gate. A wrapper that launches a
  detached gate writes one log per gate issue, which its next gate overwrites, so a
  red's log was gone once the remainder re-gated (a consumer measured this on a day
  with several red gates). The train copies that log beside its capture as
  `<train>-<tag>.own.log`, ends the gate's verdict line with `; log <path>`, keeps
  the red log (`<train>.red.log`) from that copy, and prunes train logs by count
  (`train.logKeep` / `AUTOCODER_TRAIN_LOG_KEEP`, default 300 per directory; a cited
  red is kept).
