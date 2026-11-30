# tests/lib/no-real-herdr.sh — keep tests away from the developer's herdr (#461).
# Sourced by tests/run-shell-suite.sh and tests/lib/private-event-logs.sh.
#
# Inside a herdr pane the session exports HERDR_ENV=1, the pane, tab and workspace
# ids, and the socket path. The mux autodetect (start-parallel-agents.sh,
# add-worker.sh, join-parallel-agents.sh, restart-worker.sh) prefers herdr when
# HERDR_ENV=1 and a server answers, and swarm-register.sh records HERDR_PANE_ID
# as a worker's pane. A test run from such a session could therefore launch its
# swarm in the real herdr, record the suite's own pane, and close real panes.
# The suite died that way with exit 144 and no FAIL line.
#
# Unsetting the variables is not enough: herdr falls back to
# ~/.config/herdr/herdr.sock, so a test run on its own (real HOME) still reaches
# the server. HERDR_SOCKET_PATH is pointed at a path nobody listens on, inside a
# fresh private directory. A test with a herdr stub sets its own values after
# sourcing the prelude (tests/lib/fake-herdr-socket.sh does).
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_BIN_PATH
# Under the suite the runner already did this: keep its directory rather than leave
# one more empty one per test file.
case "${HERDR_SOCKET_PATH:-}" in
  */test-no-herdr.*/herdr.sock) [ -d "${HERDR_SOCKET_PATH%/herdr.sock}" ] && [ ! -e "$HERDR_SOCKET_PATH" ] && return 0 ;;
esac
_nrh_dir=$(mktemp -d "${TMPDIR:-/tmp}/test-no-herdr.XXXXXX" 2>/dev/null || mktemp -d "/tmp/test-no-herdr.XXXXXX") \
  || { echo "no-real-herdr.sh: cannot create a private herdr socket directory; refusing to run against the real herdr" >&2; exit 1; }
export HERDR_SOCKET_PATH="$_nrh_dir/herdr.sock"
unset _nrh_dir
