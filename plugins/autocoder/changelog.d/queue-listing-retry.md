### Fixed

- The queue retries a cut-off tracker call and names a shrunken listing. A consumer
  measured a labelled READY absent from one cycle's listing and present in the next
  under a transport stall. A call that a `timeout(1)` wrapper killed (exit 124 or
  137) with no output is now retried like a transport error, for reads and listings
  alike (the same three pauses); a listing that still fails ends the plan, as
  before. A listing with fewer items than the last complete one is planned and the
  plan log says `listing shrank <n> -> <m>; the missing items: #...` (the daemon's
  tick log too).
