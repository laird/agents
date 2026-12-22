# tests/lib/file-time.sh — set a file's modification time the same way on Linux and macOS (#694).
# BSD touch -d takes only an ISO timestamp, while GNU touch also takes `@epoch` and relative text
# such as `2 days ago`. python3's os.utime takes an epoch on both. Like touch, a missing file is
# created.
#   touch_at <epoch> <file>...       access and modification time = <epoch>
#   touch_ago <seconds> <file>...    access and modification time = now - <seconds>
touch_at() {
  local t="$1"; shift
  python3 -I -c 'import os, sys
t = int(sys.argv[1])
for f in sys.argv[2:]:
    open(f, "a").close()
    os.utime(f, (t, t))' "$t" "$@"
}
touch_ago() { local s="$1"; shift; touch_at "$(( $(date +%s) - s ))" "$@"; }
