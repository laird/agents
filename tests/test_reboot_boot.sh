#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/lib/private-event-logs.sh"  # #255: never write the real event logs
# tests/test_reboot_boot.sh: once-per-boot reboot recovery (#275, part of #271).
#
#   1. reboot-lib.sh: boot identity (Linux boot_id, macOS kern.boottime, none)
#      and the per-user swarm-roots registry.
#   2. idle-sentinel.sh's boot wake: first run records, a changed boot id runs
#      exactly one `reboot` wake, unchanged / nested / no boot id runs none, a
#      failed recovery is retried, --dry-run changes nothing.
#   3. reboot-recover.sh --boot: once per boot under a lock, roots from the
#      registry on a tmux-only host, herdr roots, the herdr readiness wait, and
#      a sentinel tick after the boot trigger doing nothing.
#   4. reboot-recover.sh --install on each host kind: systemd user, cron only,
#      launchd (macOS), none; idempotent; --dry-run writes nothing.
#   5. swarm creation registers the root.
#
# Isolation: the state dir, boot id file, HOME (units, plists, shim) and every
# scheduler binary (systemctl, crontab, launchctl, loginctl, uname) are fakes
# under $T. Install runs use a PATH farm without the real ones, so nothing here
# reaches the operator's user manager, crontab or launchd.

set -u
PASS=0; FAIL=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/plugins/autocoder/scripts"
RR="$SCRIPTS/reboot-recover.sh"
SENTINEL="$SCRIPTS/idle-sentinel.sh"

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
has()  { if printf '%s' "$3" | grep -qF -- "$2"; then pass "$1"; else fail "$1: '$2' not in: $3"; fi; }
hasnt(){ if printf '%s' "$3" | grep -qF -- "$2"; then fail "$1: unexpected '$2' in: $3"; else pass "$1"; fi; }
eq()   { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: wanted '$2', got '$3'"; fi; }

T=$(mktemp -d)
trap 'herdr_socket_stop; rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
# herdr's socket (#372): a private listener, never the real ~/.config one; waits off.
source "$(dirname "${BASH_SOURCE[0]}")/lib/fake-herdr-socket.sh"
herdr_socket_start
export AUTOCODER_REBOOT_PANE_WAIT=0
export AUTOCODER_REBOOT_STATE_DIR="$T/state" AUTOCODER_BOOT_ID_FILE="$T/boot_id"
unset AUTOCODER_REBOOT_RECOVER AUTOCODER_AGENT HERDR_PANE_ID
# The shim also searches Grok's plugin dir under the caller's HOME (#463): an
# operator with autocoder installed for Grok would otherwise run that real
# reboot-recover.sh in the fallback case instead of the fake one.
mkdir -p "$T/no-grok-plugins"
export AUTOCODER_GROK_PLUGINS="$T/no-grok-plugins"
STAMP="$T/state/last-boot-id"
mkdir -p "$T/bin"

# Fakes shared by every section. systemctl: user manager up unless
# SYSTEMCTL_DOWN=1; is-enabled herdr.service only with HERDR_SERVICE=1, our
# boot unit only with FAKE_UNIT_ENABLED=1; default.target is FAKE_DEFAULT_TARGET
# (inactive), herdr.service active only with HERDR_ACTIVE=1; `show` reports FAKE_UNIT_STATE / _RESULT / _START for the unit.
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/systemctl.calls"
[ "$1" = --user ] || exit 1
[ "${SYSTEMCTL_DOWN:-0}" = 1 ] && exit 1
case "$2" in
  show-environment) echo "HOME=$HOME" ;;
  is-enabled) case "$3" in
                herdr.service) [ "${HERDR_SERVICE:-0}" = 1 ] ;;
                *) [ "${FAKE_UNIT_ENABLED:-0}" = 1 ] ;;
              esac ;;
  is-active) case "$3" in
               herdr.service) [ "${HERDR_ACTIVE:-0}" = 1 ] && echo active || echo activating; [ "${HERDR_ACTIVE:-0}" = 1 ] ;;
               *) echo "${FAKE_DEFAULT_TARGET:-inactive}"; [ "${FAKE_DEFAULT_TARGET:-inactive}" = active ] ;;
             esac ;;
  show) printf 'ActiveState=%s\nResult=%s\nExecMainStartTimestampMonotonic=%s\n' \
          "${FAKE_UNIT_STATE:-inactive}" "${FAKE_UNIT_RESULT:-success}" "${FAKE_UNIT_START:-0}" ;;
  *) exit 0 ;;
esac
EOF
# systemd-analyze: prints FAKE_VERIFY_OUT (a cycle report, or nothing), exits 0 like the real one.
printf '#!/bin/bash\necho "$*" >> "$FAKE_DIR/analyze.calls"\n[ -n "${FAKE_VERIFY_OUT:-}" ] && echo "$FAKE_VERIFY_OUT" >&2\nexit 0\n' > "$T/bin/systemd-analyze"
printf '#!/bin/bash\necho "Linger=${FAKE_LINGER:-yes}"\n' > "$T/bin/loginctl"
printf '#!/bin/bash\necho "${FAKE_UNAME:-Linux}"\n' > "$T/bin/uname"
printf '#!/bin/bash\n[ "$2" = kern.boottime ] && echo "{ sec = 1700000000, usec = 42 } Tue Nov 14 22:13:20 2023"\n' > "$T/bin/sysctl"
# crontab backed by a file: -l prints, - replaces.
cat > "$T/bin/crontab" <<'EOF'
#!/bin/bash
case "$1" in
  -l) [ -f "$CRONTAB_STORE" ] && cat "$CRONTAB_STORE" || exit 1 ;;
  -)  cat > "$CRONTAB_STORE" ;;
esac
EOF
printf '#!/bin/bash\necho "$*" >> "$FAKE_DIR/launchctl.calls"\n' > "$T/bin/launchctl"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/pgrep"
# Dead herdr / dead tmux / dead cmux: a host with no multiplexer running.
for b in herdr tmux cmux; do printf '#!/bin/bash\nexit 1\n' > "$T/bin/$b"; done
chmod +x "$T"/bin/*
export FAKE_DIR="$T" CRONTAB_STORE="$T/crontab" AUTOCODER_HERDR_PROBE_SECONDS=2 AUTOCODER_MUX_TIMEOUT_SECONDS=5

# ── 1. reboot-lib.sh ─────────────────────────────────────────────────────────
lib() { PATH="$T/bin:$PATH" bash -c "source '$SCRIPTS/reboot-lib.sh'; $1"; }
echo "aaa-111" > "$T/boot_id"
eq "boot id read from the boot_id file" "aaa-111" "$(lib boot_id_current)"
eq "boot id source names the file" "file:$T/boot_id" "$(lib boot_id_source)"
rm -f "$T/boot_id"
eq "no boot_id file on Linux: no boot id" "none" "$(lib boot_id_source)"
lib boot_id_current >/dev/null && fail "boot_id_current succeeded with no source" || pass "no boot id → boot_id_current fails"
eq "macOS: kern.boottime" "1700000000.42" "$(FAKE_UNAME=Darwin lib boot_id_current)"
eq "macOS: source is kern.boottime" "kern.boottime" "$(FAKE_UNAME=Darwin lib boot_id_source)"

mkdir -p "$T/r1" "$T/r2"
ln -s "$T/r1" "$T/r1-link"
lib "swarm_roots_register '$T/r1'; swarm_roots_register '$T/r1-link'; swarm_roots_register '$T/r2'; swarm_roots_register '$T/r1'; swarm_roots_register '$T/missing'"
eq "registry: deduplicated, physical paths, missing dirs not added" "$T/r1
$T/r2" "$(cat "$T/state/swarm-roots")"
rmdir "$T/r2"
eq "registry list skips roots that no longer exist" "$T/r1" "$(lib swarm_roots_list)"
rm -rf "$T/state"

# ── 2. the sentinel's boot wake ──────────────────────────────────────────────
P="$T/proj"
mkdir -p "$P/.autocoder" "$T/issues"/{open,working,blocked,closed}
git init -q "$P"
printf '{"issueSource":"file","issueDir":"%s"}\n' "$T/issues" > "$P/.autocoder.json"
# Fake recovery: records its call; stamps the boot like the real one unless FAKE_RR_RC is set.
cat > "$T/fake-rr" <<'EOF'
#!/bin/bash
echo "RR $* nested=${AUTOCODER_REBOOT_RECOVER:-}" >> "$FAKE_DIR/rr.calls"
[ -n "${FAKE_RR_RC:-}" ] && exit "$FAKE_RR_RC"
mkdir -p "$AUTOCODER_REBOOT_STATE_DIR" && cat "$AUTOCODER_BOOT_ID_FILE" > "$AUTOCODER_REBOOT_STATE_DIR/last-boot-id"
EOF
chmod +x "$T/fake-rr"
tick() { PATH="$T/bin:$PATH" ISSUE_SOURCE=file AUTOCODER_REBOOT_RECOVER_SCRIPT="$T/fake-rr" bash "$SENTINEL" --once --project "$P" "$@" 2>&1; }
calls() { grep -c . "$T/rr.calls" 2>/dev/null || echo 0; }

echo "boot-1" > "$T/boot_id"
tick >/dev/null
eq "first run records the boot id" "boot-1" "$(cat "$STAMP" 2>/dev/null)"
eq "first run fires no reboot wake" 0 "$(calls)"
tick >/dev/null
eq "unchanged boot id → no reboot wake" 0 "$(calls)"

echo "boot-2" > "$T/boot_id"
tick >/dev/null
eq "changed boot id → exactly one recovery run" 1 "$(calls)"
has "recovery gets --boot and this project" "RR --boot --project $P nested=" "$(cat "$T/rr.calls")"
has "logged as a reboot wake that skips dedup" "WAKE reason=reboot (boot boot-1 -> boot-2; duty wake, dedup skipped)" "$(cat "$P/.autocoder/sentinel.log")"
eq "state records the reboot wake" "reboot" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["last_wake"]["reason"])' "$P/.autocoder/sentinel-state.json")"
tick >/dev/null
eq "next tick, same boot → no second wake" 1 "$(calls)"

echo "boot-3" > "$T/boot_id"
AUTOCODER_REBOOT_RECOVER=1 tick >/dev/null
eq "tick started by reboot-recover.sh skips its own boot wake" 1 "$(calls)"

FAKE_RR_RC=1 tick >/dev/null
eq "failed recovery: called" 2 "$(calls)"
eq "failed recovery leaves the old stamp" "boot-2" "$(cat "$STAMP")"
FAKE_RR_RC=1 tick >/dev/null
eq "failed recovery is retried next tick" 3 "$(calls)"

echo "boot-4" > "$T/boot_id"
OUT=$(tick --dry-run)
has "--dry-run names the reboot wake" "DRY-RUN boot id changed (boot-2 -> boot-4): would run reboot wake" "$OUT"
eq "--dry-run runs no recovery" 3 "$(calls)"
eq "--dry-run leaves the stamp" "boot-2" "$(cat "$STAMP")"

# #280: the boot unit is enabled, startup has finished, and it never started
# (systemd dropped its job): the boot wake says so, once per boot.
SLOG="$P/.autocoder/sentinel.log"
missed() { FAKE_UNIT_ENABLED=1 FAKE_DEFAULT_TARGET="${DT:-active}" FAKE_RR_RC=1 tick >/dev/null; grep -c "boot trigger did not recover boot boot-5" "$SLOG"; }
echo "boot-5" > "$T/boot_id"
eq "startup not finished: no report (the unit may still run)" 0 "$(DT=activating missed)"
FAKE_UNIT_ENABLED=1 FAKE_DEFAULT_TARGET=active FAKE_UNIT_STATE=activating FAKE_UNIT_START=0 FAKE_RR_RC=1 tick >/dev/null
eq "unit still running (activating): no report" 0 "$(grep -c "boot trigger did not recover boot boot-5" "$SLOG")"
OUT=$(FAKE_UNIT_ENABLED=1 FAKE_DEFAULT_TARGET=active tick --dry-run)
has "--dry-run names the missed trigger" "DRY-RUN would notify: the boot trigger did not recover boot boot-5" "$OUT"
eq "--dry-run notifies nothing" 0 "$(grep -c "boot trigger did not recover boot boot-5" "$SLOG")"
eq "unit enabled, startup done, never started: reported" 1 "$(missed)"
eq "...and records the boot as reported" "boot-5" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("boot_trigger_missed_reported",""))' "$P/.autocoder/sentinel-state.json")"
has "...naming the dropped job and how to check" "did not start this boot (systemd dropped its start job; check: systemd-analyze --user verify default.target)" "$(cat "$SLOG")"
eq "...once per boot, not every retry tick" 1 "$(missed)"
echo "boot-6" > "$T/boot_id"
FAKE_UNIT_ENABLED=1 FAKE_DEFAULT_TARGET=active FAKE_UNIT_START=12345 FAKE_UNIT_RESULT=exit-code FAKE_RR_RC=1 tick >/dev/null
has "unit ran and failed: reported with its result" "ran this boot and failed (Result=exit-code" "$(cat "$SLOG")"
echo "boot-7" > "$T/boot_id"
FAKE_DEFAULT_TARGET=active FAKE_RR_RC=1 tick >/dev/null
hasnt "unit not enabled (cron/launchd/no trigger): nothing reported" "recover boot boot-7" "$(cat "$SLOG")"

rm -f "$T/boot_id"
N0=$(calls)
OUT=$(tick); RC=$?
eq "no boot id: tick exits 0" 0 "$RC"
eq "no boot id: no reboot wake" "$N0" "$(calls)"
tick >/dev/null
eq "no boot id: logged once, not every tick" 1 "$(grep -c 'REBOOT check off' "$P/.autocoder/sentinel.log")"

# ── 3. reboot-recover.sh --boot ──────────────────────────────────────────────
rm -rf "$T/state" "$T/rr.calls"
cat > "$T/sentinel-stub" <<'EOF'
#!/bin/bash
echo "SENTINEL $3 recover=${AUTOCODER_REBOOT_RECOVER:-}" >> "$FAKE_DIR/sentinel.calls"
EOF
chmod +x "$T/sentinel-stub"
mkswarm() {
  git init -q "$T/$1"
  git -C "$T/$1" -c user.email=t@e -c user.name=T commit -q --allow-empty -m init
  git -C "$T/$1" worktree add -q -b "wt-$1" "$T/$1-wt-1"
}
mkswarm alpha; mkswarm beta
lib "swarm_roots_register '$T/alpha'; swarm_roots_register '$T/beta'; swarm_roots_register '$T/gone'"
# tmux-only host: a live tmux, a herdr that never answers, no herdr service.
mkdir -p "$T/tmuxbin"
printf '#!/bin/bash\nexit 0\n' > "$T/tmuxbin/tmux"; chmod +x "$T/tmuxbin/tmux"
boot() { PATH="$1:$T/bin:$PATH" AUTOCODER_REBOOT_SENTINEL="$T/sentinel-stub" bash "$RR" --boot "${@:2}" 2>&1; }

echo "new-boot" > "$T/boot_id"
OUT=$(cd "$T" && boot "$T/tmuxbin")
has "no stamp yet: records, recovers nothing" "no boot recorded yet" "$OUT"
eq "no stamp yet: stamp written" "new-boot" "$(cat "$STAMP")"
[ ! -f "$T/sentinel.calls" ] && pass "no stamp yet: no manager started" || fail "managers started on first run"

echo "old-boot" > "$STAMP"
OUT=$(cd "$T" && boot "$T/tmuxbin")
has "tmux host detected" " mux=tmux " "$OUT"
has "detection names scheduler and boot id" "scheduler=systemd-user" "$OUT"
has "herdr installed but no service: not started, said so" "not running and not a user service here; not starting it" "$OUT"
has "registry root alpha recovered" "SENTINEL $T/alpha recover=1" "$(cat "$T/sentinel.calls")"
has "registry root beta recovered" "SENTINEL $T/beta recover=1" "$(cat "$T/sentinel.calls")"
eq "exactly two managers started" 2 "$(grep -c . "$T/sentinel.calls")"
[ -e "$T/alpha/.autocoder/wake" ] && pass "wake file written for the sentinel spawn" || fail "no wake file in alpha"
eq "stamp written after recovery" "new-boot" "$(cat "$STAMP")"
OUT=$(cd "$T" && boot "$T/tmuxbin")
has "second trigger in the same boot does nothing" "already recovered; nothing to do" "$OUT"
eq "second trigger started no manager" 2 "$(grep -c . "$T/sentinel.calls")"

echo "boot-x" > "$T/boot_id"
ln -s "$$ boot-x" "$T/state/reboot-recover.lock"
OUT=$(cd "$T" && boot "$T/tmuxbin")
has "a live lock holder this boot: leave it to finish" "another recovery (pid $$) is running" "$OUT"
eq "locked out: stamp untouched" "new-boot" "$(cat "$STAMP")"
rm -f "$T/state/reboot-recover.lock"; ln -s "999999 boot-x" "$T/state/reboot-recover.lock"
OUT=$(cd "$T" && boot "$T/tmuxbin")
eq "a dead holder's lock is taken over" "boot-x" "$(cat "$STAMP")"
[ ! -L "$T/state/reboot-recover.lock" ] && pass "lock released after the run" || fail "lock left behind"
# A lock left by a crash before the reboot, its pid now reused by a live process.
echo "boot-x2" > "$T/boot_id"
ln -s "$$ boot-x" "$T/state/reboot-recover.lock"
OUT=$(cd "$T" && boot "$T/tmuxbin")
has "a lock from an earlier boot is stale even with a live pid" "removing a stale lock ($$ boot-x)" "$OUT"
eq "...and recovery ran" "boot-x2" "$(cat "$STAMP")"

# An older build's directory lock is replaced, not nested into.
echo "boot-x3" > "$T/boot_id"
mkdir -p "$T/state/reboot-recover.lock"; echo 999999 > "$T/state/reboot-recover.lock/pid"
OUT=$(cd "$T" && boot "$T/tmuxbin")
eq "a directory lock from an older build is replaced" "boot-x3" "$(cat "$STAMP")"
[ ! -e "$T/state/reboot-recover.lock" ] && pass "...and nothing is left behind" || fail "lock left: $(ls -la "$T/state")"

# A swarm that fails keeps the boot unrecorded; the retry covers only it.
cat > "$T/sentinel-flaky" <<'EOF'
#!/bin/bash
echo "SENTINEL $3" >> "$FAKE_DIR/flaky.calls"
case "$3" in */beta) exit "${BETA_RC:-1}" ;; esac
EOF
chmod +x "$T/sentinel-flaky"
flaky() { PATH="$T/tmuxbin:$T/bin:$PATH" AUTOCODER_REBOOT_SENTINEL="$T/sentinel-flaky" bash "$RR" --boot 2>&1; }
echo "boot-f" > "$T/boot_id"
OUT=$(cd "$T" && flaky)
has "a failed swarm: boot left unrecorded" "1 swarm(s) not recovered (attempt 1 of 3)" "$OUT"
eq "a failed swarm: stamp not written" "boot-x3" "$(cat "$STAMP")"
OUT=$(cd "$T" && flaky)
has "retry skips the swarm already recovered" "$T/alpha: recovered earlier this boot" "$OUT"
eq "retry ran only the failed swarm" "1" "$(grep -c "SENTINEL $T/alpha" "$T/flaky.calls")"
OUT=$(cd "$T" && flaky)
has "after 3 failed attempts the boot is recorded anyway" "still not recovered after 3 attempts" "$OUT"
eq "...stamp written" "boot-f" "$(cat "$STAMP")"
OUT=$(cd "$T" && flaky)
has "...and no more retries" "already recovered; nothing to do" "$OUT"
echo "boot-g" > "$T/boot_id"; : > "$T/flaky.calls"
OUT=$(cd "$T" && BETA_RC=0 flaky)
eq "the next boot starts fresh (both swarms again)" "2" "$(grep -c SENTINEL "$T/flaky.calls")"

# herdr is a user service here but does not answer: wait (0s in tests), report, go on.
echo "boot-y" > "$T/boot_id"
OUT=$(cd "$T" && HERDR_SERVICE=1 AUTOCODER_REBOOT_MUX_WAIT=0 boot "$T/tmuxbin")
has "herdr service silent: waits, reports, continues" "herdr.service did not answer within 0s; continuing without it" "$OUT"
eq "recovery still ran" "boot-y" "$(cat "$STAMP")"

# Boot trigger with a fake herdr holding the two roots (workspaces, no agent
# panes) → a manager started in both; then a sentinel tick sees the same boot.
mkdir -p "$T/herdrbin"
cat > "$T/herdrbin/herdr" <<EOF
#!/bin/bash
case "\$1 \$2" in
  "workspace list") echo '{"result":{"workspaces":[{"cwd":"$T/alpha-wt-1"},{"cwd":"$T/beta"}]}}' ;;
  "agent list") echo '{"result":{"agents":[]}}' ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$T/herdrbin/herdr"
rm -f "$T/state/swarm-roots" "$T/sentinel.calls"
echo "boot-z" > "$T/boot_id"
OUT=$(cd "$T" && boot "$T/herdrbin")
has "herdr host detected" " mux=herdr " "$OUT"
eq "herdr roots: a manager started in both" "SENTINEL $T/alpha recover=1
SENTINEL $T/beta recover=1" "$(sort "$T/sentinel.calls")"
hasnt "herdr is no user service there: no service wait" "herdr.service" "$OUT"

# herdr is a user service, but the server that answers is not the service's
# (#372: the unit crash-loops behind a stray server): wait, say so, use it.
echo "boot-s1" > "$T/boot_id"
OUT=$(cd "$T" && HERDR_SERVICE=1 AUTOCODER_REBOOT_MUX_WAIT=0 boot "$T/herdrbin")
has "service not active behind an answering server: said so" "a herdr server answers but herdr.service is not active after 0s" "$OUT"
has "...and recovery uses the server that answers" " mux=herdr " "$OUT"
echo "boot-s2" > "$T/boot_id"
OUT=$(cd "$T" && HERDR_SERVICE=1 HERDR_ACTIVE=1 AUTOCODER_REBOOT_MUX_WAIT=0 boot "$T/herdrbin")
hasnt "service active and answering: no complaint" "herdr.service" "$OUT"
cat > "$T/rr-wrap" <<EOF
#!/bin/bash
echo "WRAP \$*" >> "$T/rr.calls"
exec bash "$RR" "\$@"
EOF
chmod +x "$T/rr-wrap"
PATH="$T/bin:$PATH" ISSUE_SOURCE=file AUTOCODER_REBOOT_RECOVER_SCRIPT="$T/rr-wrap" bash "$SENTINEL" --once --project "$P" >/dev/null 2>&1
[ ! -f "$T/rr.calls" ] && pass "sentinel tick after the boot trigger: same boot, no recovery" || fail "sentinel re-ran recovery: $(cat "$T/rr.calls")"

rm -f "$T/boot_id"
OUT=$(cd "$T" && boot "$T/tmuxbin"); RC=$?
has "--boot with no boot id: skipped, no error" "boot check skipped" "$OUT"
eq "--boot with no boot id exits 0" 0 "$RC"

# ── 4. --install, per host ───────────────────────────────────────────────────
SAFE="$T/safebin"; mkdir -p "$SAFE"
IFS=: read -ra _dirs <<< "$PATH"
for _d in "${_dirs[@]}"; do
  [ -d "$_d" ] || continue
  for _f in "$_d"/*; do
    _n=${_f##*/}
    case "$_n" in crontab|systemctl|systemd-analyze|loginctl|launchctl|uname|pgrep|herdr|tmux|cmux|sysctl) continue ;; esac
    [ -e "$SAFE/$_n" ] || { [ -x "$_f" ] && [ ! -d "$_f" ] && ln -s "$_f" "$SAFE/$_n" 2>/dev/null; }
  done
done
# hostbin <names...>: a PATH dir holding only the named fakes.
hostbin() { local d="$T/host-$RANDOM$RANDOM" b; mkdir -p "$d"; for b in uname pgrep "$@"; do ln -s "$T/bin/$b" "$d/$b"; done; echo "$d"; }
install_on() {  # install_on <hostbin> [VAR=val...] -- [args]
  local hb="$1"; shift
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  env -i HOME="$H" PATH="$hb:$SAFE" FAKE_DIR="$T" CRONTAB_STORE="$T/crontab" \
    AUTOCODER_REBOOT_STATE_DIR="$T/state" AUTOCODER_BOOT_ID_FILE="$T/boot_id" ${envs[@]+"${envs[@]}"} \
    bash "$RR" --install "$@" 2>&1
}
echo "inst-boot" > "$T/boot_id"

# systemd user (Arch, Ubuntu, Fedora...), lingering off.
H="$T/home-sd"; rm -rf "$T/state" "$T/systemctl.calls"; mkdir -p "$H"
HB=$(hostbin systemctl systemd-analyze loginctl)
OUT=$(install_on "$HB" FAKE_LINGER=no)
UNIT="$H/.config/systemd/user/autocoder-reboot-recover.service"
has "systemd: detection line" "scheduler=systemd-user linger=no mux=- boot_id=file:$T/boot_id state=$T/state" "$OUT"
[ -f "$UNIT" ] && pass "systemd: unit written" || fail "systemd: no unit: $OUT"
eq "systemd: no ordering on a unit we do not own (#280)" "After=network-online.target" "$(grep '^After=' "$UNIT" 2>/dev/null)"
hasnt "systemd: not ordered after herdr.service" "herdr.service" "$(grep -E '^(After|Before|Requires|BindsTo|PartOf)=' "$UNIT" 2>/dev/null)"
has "systemd: install checks default.target for ordering cycles" "--user verify default.target" "$(cat "$T/analyze.calls" 2>/dev/null)"
has "systemd: oneshot" "Type=oneshot" "$(cat "$UNIT" 2>/dev/null)"
has "systemd: wanted by default.target" "WantedBy=default.target" "$(cat "$UNIT" 2>/dev/null)"
has "systemd: runs the shim with --boot" "ExecStart=\"$H/.local/bin/autocoder-reboot-recover\" --boot" "$(cat "$UNIT" 2>/dev/null)"
has "systemd: PATH captured at install" "Environment=\"PATH=$HB:$SAFE\"" "$(cat "$UNIT" 2>/dev/null)"
has "systemd: state dir carried (a custom XDG_STATE_HOME still finds the stamp)" "Environment=\"AUTOCODER_REBOOT_STATE_DIR=$T/state\"" "$(cat "$UNIT" 2>/dev/null)"
OUT2=$(install_on "$HB:relative/bin:." -- --dry-run)
hasnt "systemd: relative PATH entries are not baked into the unit" "relative/bin" "$OUT2"
has "systemd: enabled" "--user enable autocoder-reboot-recover.service" "$(cat "$T/systemctl.calls")"
has "systemd: linger off is warned, with the command" "loginctl enable-linger" "$OUT"
eq "install stamps this boot" "inst-boot" "$(cat "$STAMP")"
cmp -s "$SCRIPTS/idle-sentinel-shim.sh" "$H/.local/bin/autocoder-reboot-recover" && [ -x "$H/.local/bin/autocoder-reboot-recover" ] \
  && pass "shim installed, executable" || fail "shim not installed"
mkdir -p "$T/emptycache"
SHIMOUT=$(AUTOCODER_PLUGIN_CACHE="$T/emptycache" AUTOCODER_REBOOT_FALLBACK="$T/fake-rr" FAKE_DIR="$T" "$H/.local/bin/autocoder-reboot-recover" --boot 2>&1; tail -1 "$T/rr.calls" 2>/dev/null)
has "shim under its reboot name runs reboot-recover (fallback)" "RR --boot" "$SHIMOUT"
mkdir -p "$T/cache/mkt/autocoder/9.1.0/scripts"
printf '#!/bin/bash\necho "CACHED-RR $*"\n' > "$T/cache/mkt/autocoder/9.1.0/scripts/reboot-recover.sh"
printf '#!/bin/bash\necho "CACHED-SENTINEL $*"\n' > "$T/cache/mkt/autocoder/9.1.0/scripts/idle-sentinel.sh"
eq "shim under its reboot name resolves the newest plugin's reboot-recover.sh" "CACHED-RR --boot" \
  "$(AUTOCODER_PLUGIN_CACHE="$T/cache" "$H/.local/bin/autocoder-reboot-recover" --boot)"
cp "$H/.local/bin/autocoder-reboot-recover" "$T/autocoder-idle-sentinel"
eq "the same shim under the sentinel name still resolves idle-sentinel.sh" "CACHED-SENTINEL --once" \
  "$(AUTOCODER_PLUGIN_CACHE="$T/cache" "$T/autocoder-idle-sentinel" --once)"
N=$(grep -c daemon-reload "$T/systemctl.calls")
OUT=$(install_on "$HB")
eq "systemd: second install rewrites nothing (no daemon-reload)" "$N" "$(grep -c daemon-reload "$T/systemctl.calls")"

# An ordering cycle through our unit fails the install and disables the unit.
OUT=$(install_on "$HB" "FAKE_VERIFY_OUT=herdr.service: Found ordering cycle: default.target/start after autocoder-reboot-recover.service/start after herdr.service/start - after default.target"); RC=$?
eq "systemd: an ordering cycle fails --install" 1 "$RC"
has "...and says which" "is in an ordering cycle, so systemd would drop it at boot" "$OUT"
has "...and disables the unit again" "--user disable autocoder-reboot-recover.service" "$(cat "$T/systemctl.calls")"
OUT=$(install_on "$HB" "FAKE_VERIFY_OUT=foo.service: Found ordering cycle: foo.service/start after bar.service/start - after foo.service"); RC=$?
eq "systemd: a cycle not involving our unit does not fail --install" 0 "$RC"

# Acceptance (#280): a host herdr.service ordered After=default.target and our
# unit, both enabled, make no cycle. Checked with the real systemd-analyze
# against a private unit path; the unit as #275 wrote it does, which proves
# the check can see one.
# systemd-analyze --user needs a user manager, which cannot start without a
# runtime dir (no XDG_RUNTIME_DIR, e.g. a detached job's shell, #316): probe
# it on an empty unit path and skip the live check rather than fail it.
sd_user_ok() {
  mkdir -p "$T/sd-probe"
  ! SYSTEMD_UNIT_PATH="$T/sd-probe:" systemd-analyze --user verify default.target 2>&1 \
    | grep -qF "Failed to initialize manager"
}
if ! command -v systemd-analyze >/dev/null 2>&1; then
  pass "systemd-analyze not installed: the no-foreign-After assertions above cover the unit"
elif ! sd_user_ok; then
  pass "systemd-analyze --user cannot start a user manager here (no XDG_RUNTIME_DIR?): live cycle check skipped"
else
  UD="$T/unitdir"; mkdir -p "$UD/default.target.wants"
  printf '[Unit]\nAfter=default.target\n[Service]\nExecStart=/bin/true\n[Install]\nWantedBy=default.target\n' > "$UD/herdr.service"
  cp "$UNIT" "$UD/autocoder-reboot-recover.service"
  ln -s ../herdr.service "$UD/default.target.wants/herdr.service"
  ln -s ../autocoder-reboot-recover.service "$UD/default.target.wants/autocoder-reboot-recover.service"
  # Stock units come from the default path (the trailing colon); count only
  # cycles through our unit, so one among the host's own units is not ours.
  verify() { SYSTEMD_UNIT_PATH="$UD:" systemd-analyze --user verify default.target 2>&1 | grep -F "ordering cycle" | grep -F autocoder-reboot-recover; }
  eq "real systemd-analyze: herdr After=default.target + our unit → no cycle" "" "$(verify)"
  sed -i.bak 's/^After=.*/After=herdr.service network-online.target/' "$UD/autocoder-reboot-recover.service"
  has "real systemd-analyze: the old After=herdr.service unit → cycle (check is live)" "ordering cycle" "$(verify)"
fi

# cron only: WSL without systemd, containers.
H="$T/home-cron"; rm -rf "$T/state"; mkdir -p "$H"
echo "0 * * * * other-job" > "$T/crontab"
HB=$(hostbin crontab)
OUT=$(install_on "$HB")
has "cron: detection line" "scheduler=cron" "$OUT"
eq "cron: one @reboot line, other jobs kept" "2" "$(grep -c . "$T/crontab")"
has "cron: @reboot carries PATH, state dir and fallback, runs the shim with --boot" "@reboot PATH='$HB:$SAFE' AUTOCODER_REBOOT_STATE_DIR='$T/state' AUTOCODER_REBOOT_FALLBACK='$RR' '$H/.local/bin/autocoder-reboot-recover' --boot >> '$T/state/reboot-recover.log' 2>&1 # autocoder-reboot-recover" "$(cat "$T/crontab")"
eq "state dir is private (0700)" "700" "$(stat -c %a "$T/state" 2>/dev/null || stat -f %Lp "$T/state")"
install_on "$HB" >/dev/null
eq "cron: second install adds nothing" "2" "$(grep -c . "$T/crontab")"
[ ! -e "$H/.config/systemd" ] && pass "cron: no systemd unit" || fail "cron: unit written"

# macOS: launchd agent with RunAtLoad.
H="$T/home-mac"; rm -rf "$T/state" "$T/launchctl.calls"; mkdir -p "$H"
HB=$(hostbin launchctl crontab sysctl)
rm -f "$T/crontab"
OUT=$(install_on "$HB" FAKE_UNAME=Darwin AUTOCODER_BOOT_ID_FILE="$T/no-such-file")
has "macOS: detection line" "os=macos scheduler=launchd linger=n/a mux=- boot_id=kern.boottime" "$OUT"
PL="$H/Library/LaunchAgents/com.autocoder.reboot-recover.plist"
eq "macOS: plist parses; RunAtLoad; shim --boot; PATH" "True True ['--boot'] True" "$(python3 - "$PL" <<'PY' 2>&1
import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
print(d["RunAtLoad"], d["ProgramArguments"][0].endswith("/.local/bin/autocoder-reboot-recover"), d["ProgramArguments"][1:], "PATH" in d["EnvironmentVariables"])
PY
)"
has "macOS: loaded with launchctl bootstrap" "bootstrap gui/" "$(cat "$T/launchctl.calls" 2>/dev/null)"
[ ! -s "$T/crontab" ] && pass "macOS: no cron entry" || fail "macOS: cron entry written"
eq "macOS: install stamps kern.boottime" "1700000000.42" "$(cat "$STAMP")"

# Nothing to schedule with.
H="$T/home-none"; rm -rf "$T/state"; mkdir -p "$H"
HB=$(hostbin)
OUT=$(install_on "$HB"); RC=$?
has "no scheduler: said so" "No boot scheduler on this host" "$OUT"
eq "no scheduler: exit 0" 0 "$RC"
[ ! -e "$H/.local/bin/autocoder-reboot-recover" ] && pass "no scheduler: nothing installed" || fail "no scheduler: shim installed"

# --dry-run writes nothing.
H="$T/home-dry"; rm -rf "$T/state" "$T/systemctl.calls"; mkdir -p "$H"
HB=$(hostbin systemctl loginctl)
OUT=$(install_on "$HB" -- --dry-run)
has "dry run prints the unit" "DRY-RUN would write $H/.config/systemd/user/autocoder-reboot-recover.service" "$OUT"
has "dry run prints the ordering it will use" "ordering: After=network-online.target, WantedBy=default.target; no ordering on herdr.service" "$OUT"
has "dry run names the cycle check" "DRY-RUN would check for ordering cycles" "$OUT"
[ ! -e "$H/.config" ] && [ ! -e "$H/.local" ] && [ ! -e "$T/state" ] && pass "dry run writes nothing" || fail "dry run wrote files"
hasnt "dry run enables nothing" "enable" "$(cat "$T/systemctl.calls" 2>/dev/null)"

# --ensure honours AUTOCODER_BOOT_TRIGGER=off.
H="$T/home-off"; rm -rf "$T/state" "$T/systemctl.calls"; mkdir -p "$H" "$T/offproj"
git init -q "$T/offproj"
HB=$(hostbin systemctl loginctl)
OUT=$(env -i HOME="$H" PATH="$HB:$SAFE" FAKE_DIR="$T" AUTOCODER_REBOOT_STATE_DIR="$T/state" AUTOCODER_BOOT_ID_FILE="$T/boot_id" \
  AUTOCODER_BOOT_TRIGGER=off bash "$SENTINEL" --ensure --dry-run --project "$T/offproj" 2>&1)
has "--ensure with AUTOCODER_BOOT_TRIGGER=off installs no boot trigger" "AUTOCODER_BOOT_TRIGGER=off: no host boot trigger installed" "$OUT"
hasnt "...and does not plan one" "autocoder-reboot-recover.service" "$OUT"
OUT=$(env -i HOME="$H" PATH="$HB:$SAFE" FAKE_DIR="$T" AUTOCODER_REBOOT_STATE_DIR="$T/state" AUTOCODER_BOOT_ID_FILE="$T/boot_id" \
  bash "$SENTINEL" --ensure --dry-run --project "$T/offproj" 2>&1)
has "--ensure plans the boot trigger by default" "DRY-RUN would write $H/.config/systemd/user/autocoder-reboot-recover.service" "$OUT"

# ── 5. swarm creation registers the root ─────────────────────────────────────
rm -rf "$T/state"
(cd "$T/alpha-wt-1" && bash "$SCRIPTS/swarm-register.sh" >/dev/null 2>&1)
eq "swarm-register.sh registers the main checkout" "$T/alpha" "$(cat "$T/state/swarm-roots" 2>/dev/null)"
for s in start-parallel-agents.sh add-worker.sh; do
  grep -q 'swarm_roots_register "\$PROJECT_ROOT"' "$SCRIPTS/$s" && pass "$s registers its root" || fail "$s does not register"
done

echo ""
echo "$PASS passed / $FAIL failed / $((PASS + FAIL)) total"
[ "$FAIL" -eq 0 ]
