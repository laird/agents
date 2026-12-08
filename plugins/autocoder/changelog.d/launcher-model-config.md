### Fixed

- A pane started by a launcher script (`start-parallel-agents.sh`, `add-worker.sh`,
  `restart-worker.sh`, `idle-sentinel.sh`, and the headless `claude-worker-loop.sh`)
  now takes its `--model` from `workerModel` / `managerModel` in `.autocoder.json`
  when no model environment variable is set. Precedence is env, then
  `.autocoder.json`, then no flag, matching `fix-config.sh`. Previously `/fix`
  honoured the config key but a launched pane ignored it and ran the user's default
  model.
