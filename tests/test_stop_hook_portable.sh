#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_stop_hook_portable.sh — the stop hooks read transcript timestamps without
# GNU `date -d` (#652). BSD date has no -d, so on macOS every message looked old and the
# hook restarted the loop while the user was still talking. Each hook runs whole here,
# with a `date` that refuses -d the way BSD date does.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok - $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL - $1"; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

REAL_DATE=$(command -v date)
mkdir -p "$TMP/bin"
cat > "$TMP/bin/date" <<STUB
#!/bin/bash
for a in "\$@"; do case "\$a" in -d*|--date*) echo "date: illegal option -- d" >&2; exit 1 ;; esac; done
exec "$REAL_DATE" "\$@"
STUB
chmod +x "$TMP/bin/date"

# iso <seconds ago> <suffix>: a UTC timestamp, made with python so no date flavour matters.
iso() { python3 -c 'import sys,datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(seconds=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%S")+sys.argv[2])' "$1" "$2"; }

# run_hook <hook> <state dir> <timestamp>: run the hook in a project whose only recent
# activity is the transcript message; print what it says.
run_hook() {
  local p="$TMP/proj"
  rm -rf "$p"; mkdir -p "$p/$2"
  printf -- '---\niteration: 0\nmax_iterations: 0\nidle_sleep_minutes: 0\nintegration_branch: main\ndeploy_command:\n---\n\n/fix\n' > "$p/$2/fix-loop.local.md"
  printf '{"role":"assistant","timestamp":"%s","message":{"role":"assistant","content":[{"type":"text","text":"hi"}]}}\n' "$3" > "$TMP/transcript.jsonl"
  (cd "$p" && env -u CLAUDE_CODE_TASK_LIST_ID PATH="$TMP/bin:$PATH" bash "$REPO_ROOT/$1" <<< "{\"transcript_path\":\"$TMP/transcript.jsonl\"}" 2>&1)
}

for pair in "plugins/autocoder/hooks/stop-hook.sh .claude" ".agent/hooks/stop-hook.sh .agent"; do
  read -r hook dir <<< "$pair"
  echo "$hook"
  for suffix in Z .123Z +00:00; do
    case "$(run_hook "$hook" "$dir" "$(iso 20 "$suffix")")" in
      *"recent conversation activity"*) ok "a message 20s old ($suffix) pauses the loop" ;;
      *) fail "a message 20s old ($suffix) did not pause the loop" ;;
    esac
  done
  out=$(run_hook "$hook" "$dir" "$(iso 3600 Z)")
  case "$out" in
    *"recent conversation activity"*) fail "an hour-old message paused the loop" ;;
    *'"block"'*) ok "an hour-old message lets the loop continue" ;;
    *) fail "an hour-old message did not continue the loop: ${out:0:200}" ;;
  esac
  if grep -v '^ *#' "$REPO_ROOT/$hook" | grep -qE 'date (-d|--date)'; then fail "still calls date -d"; else ok "no date -d left"; fi
done

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
