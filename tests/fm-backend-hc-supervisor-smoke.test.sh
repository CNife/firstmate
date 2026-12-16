#!/usr/bin/env bash
# tests/fm-backend-hc-supervisor-smoke.test.sh - real herdr-core lab proof
# that hc works as an away-mode supervisor backend: a real status-
# reporting harness (omp) runs in a lab hc terminal, reads composer=empty and
# native busy=idle, proves hc's native submit confirmation, and receives an
# away-mode escalation through the omp extension transport after a completed
# turn, launched by the real daemon in its detached tmux host, followed by the
# return cleanup.
#
# Everything runs inside a bin/fm-hc-lab.sh session (unique fm-hclab-*
# HC_SESSION, scratch XDG roots, a pinned FM_HC_SOCKET, and a fleet-state
# tripwire); tests/hc-test-safety.sh owns the only sanctioned teardown. Skips
# cleanly when hc, jq, omp, or tmux is absent; provisioning or teardown
# failures are FAILs, not skips.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

HC_BIN=${FM_HC_BIN:-}
[ -n "$HC_BIN" ] || HC_BIN=$(command -v herdr-core 2>/dev/null || true)
[ -n "$HC_BIN" ] || HC_BIN=$(command -v hc 2>/dev/null || true)
if [ -z "$HC_BIN" ] || [ ! -x "$HC_BIN" ]; then
  echo "skip: hc not found (install via bin/fm-install-hc.sh or set FM_HC_BIN)"
  exit 0
fi
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the hc adapter)"; exit 0; }
command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found (required for the daemon host)"; exit 0; }
OMP_BIN=$(command -v omp 2>/dev/null || true)
if [ -z "$OMP_BIN" ] || [ ! -x "$OMP_BIN" ]; then
  echo "skip: omp not found (a real status-reporting harness is required for the hc supervisor smoke)"
  exit 0
fi
export FM_HC_BIN=$HC_BIN
export DISABLE_AUTOUPDATER=1

# shellcheck source=tests/hc-test-safety.sh
. "$ROOT/tests/hc-test-safety.sh"

TMP_ROOT=$(fm_test_tmproot fm-backend-hc-supervisor)
HC_TEST_SES=$("$ROOT/bin/fm-hc-lab.sh" name hc-sup)

cleanup_lab() {
  local rc=$?
  trap - EXIT
  if [ -n "${TMUX_ROOT:-}" ]; then
    TMUX_TMPDIR="$TMUX_ROOT" tmux kill-server 2>/dev/null || true
  fi
  if [ -n "${TARGET:-}" ] && declare -F fm_backend_kill >/dev/null 2>&1; then
    fm_backend_kill hc "$TARGET" >/dev/null 2>&1 || true
  fi
  hc_test_safe_teardown "$ROOT" "$HC_TEST_SES" || rc=1
  fm_test_cleanup
  exit "$rc"
}
trap cleanup_lab EXIT

"$ROOT/bin/fm-hc-lab.sh" provision "$HC_TEST_SES" \
  || fail "hc lab could not provision with $HC_BIN"
HC_TEST_SOCK=$("$ROOT/bin/fm-hc-lab.sh" socket "$HC_TEST_SES")
[ -n "$HC_TEST_SOCK" ] || fail "hc lab provisioned without a socket"
hc_test_refuse_if_unsafe "$HC_TEST_SES" \
  || fail "provisioned session '$HC_TEST_SES' does not satisfy the lab safety contract"

HC_LAB_DIR=$(hc_test_lab_dir)/$HC_TEST_SES
export HC_SESSION=$HC_TEST_SES FM_HC_SOCKET=$HC_TEST_SOCK
export XDG_STATE_HOME="$HC_LAB_DIR/env/xdg-state" \
  XDG_CONFIG_HOME="$HC_LAB_DIR/env/xdg-config" \
  XDG_DATA_HOME="$HC_LAB_DIR/env/xdg-data"
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE HC_SOCKET HERDR_APP_HOME
unset FM_HC_KEEP_TASKS

HOME_DIR=$TMP_ROOT/home
STATE=$HOME_DIR/state
mkdir -p "$STATE" "$HOME_DIR/config" "$HOME_DIR/data" "$HC_LAB_DIR/wt"
mkdir -p "$STATE/omp-captain-sessions"
mkdir -p "$HC_LAB_DIR/wt/.omp/extensions" "$HC_LAB_DIR/wt/.pi/extensions/lib" "$HC_LAB_DIR/wt/bin"
cp "$ROOT/.omp/extensions/fm-primary-omp-watch.ts" "$HC_LAB_DIR/wt/.omp/extensions/"
cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$HC_LAB_DIR/wt/.pi/extensions/lib/"
cp "$ROOT/bin/fm-operational-input.sh" "$HC_LAB_DIR/wt/bin/"
chmod +x "$HC_LAB_DIR/wt/bin/fm-operational-input.sh"
: > "$HOME_DIR/config/supervision-host-off"
fm_test_tasks_toml "$HOME_DIR/.tasks.toml"
cat > "$HOME_DIR/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
export FM_HOME=$HOME_DIR
unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_ROOT_OVERRIDE
unset FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_DAEMON_PRIMARY_HARNESS FM_AFK_MODE FM_AFK_LAUNCH_ENTRY
unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SESSION TERM_PROGRAM REX_BLOCK REX_SESSION
export FM_TEST_HARNESS=omp FM_TEST_SEAM=1

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source hc || fail "could not source the hc adapter"

wait_for() {
  local tries=$(( $1 * 10 ))
  shift
  while [ "$tries" -gt 0 ]; do
    "$@" && return 0
    tries=$((tries - 1))
    sleep 0.1
  done
  return 1
}

omp_idle() {
  [ "$(fm_backend_composer_state hc "$TARGET")" = empty ] \
    && [ "$(fm_backend_busy_state hc "$TARGET")" = idle ]
}

omp_busy() {
  [ "$(fm_backend_busy_state hc "$TARGET")" = busy ]
}

omp_busy_idle() {
  [ "$(fm_backend_busy_state hc "$TARGET")" = idle ]
}

LABEL=hc-sup-omp
ADDR=$(fm_backend_hc_create_task "$HC_TEST_SES" "$LABEL" "$HC_LAB_DIR/wt") \
  || fail "could not create the hc supervisor captain terminal"
TARGET="$HC_TEST_SES:$ADDR"
wait_for 10 fm_backend_hc_target_ready "$TARGET" "$LABEL" \
  || fail "new hc terminal $TARGET did not become ready"
OMP_ENV_UNSET='-u PI_SESSION_FILE -u PI_SESSION_ID -u OMP_BASH_SESSION -u PI_TOOL_CALL_ID -u PI_TERMINAL_OWNER_PID -u PI_TOUCH_ID -u PI_TOUCH_OVNFS -u PI_TOUCH_SOCK -u PI_TOUCH_SYNC -u CLAUDECODE -u PI_CODING_AGENT -u FM_TASK_ID -u FM_STATE_OVERRIDE -u FM_ROOT_OVERRIDE'
fm_backend_hc_send_text_line "$TARGET" "exec env $OMP_ENV_UNSET FM_HOME=\"$HOME_DIR\" HC_SESSION=\"$HC_TEST_SES\" HC_TERMINAL_ID=\"$ADDR\" \"$OMP_BIN\" --session-dir \"$STATE/omp-captain-sessions\"" "$LABEL" \
  || fail "could not start real omp in $TARGET"
wait_for 60 omp_idle \
  || fail "real omp did not settle idle in $TARGET (composer=$(fm_backend_composer_state hc "$TARGET"), busy=$(fm_backend_busy_state hc "$TARGET"))"
pass "hc supervisor: real omp terminal reads composer=empty and busy=idle"

wait_for 20 test -s "$STATE/extensions/omp-primary-watch/supervisor-registration.json" \
  || fail "real omp did not publish the extension supervisor registration"
REG_TARGET=$(jq -r '.target // ""' "$STATE/extensions/omp-primary-watch/supervisor-registration.json" 2>/dev/null) || REG_TARGET=
REG_BACKEND=$(jq -r '.backend // ""' "$STATE/extensions/omp-primary-watch/supervisor-registration.json" 2>/dev/null) || REG_BACKEND=
OMP_EXT_PID=$(jq -r '.pid // ""' "$STATE/extensions/omp-primary-watch/supervisor-registration.json" 2>/dev/null) || OMP_EXT_PID=
[ "$REG_TARGET" = "$TARGET" ] \
  || fail "omp extension registered supervisor target '$REG_TARGET', expected '$TARGET'"
[ "$REG_BACKEND" = hc ] || fail "omp extension registered supervisor backend '$REG_BACKEND', expected hc"
case "$OMP_EXT_PID" in ''|*[!0-9]*) fail "omp extension registration lacks a numeric pid: '$OMP_EXT_PID'" ;; esac
printf '%s\n' "$OMP_EXT_PID" > "$STATE/.lock"
pass "hc supervisor: real omp extension registered target $TARGET as the primary session"

raw=$("$ROOT/bin/fm-hc-lab.sh" run "$HC_TEST_SES" send --json "$ADDR" --wait --timeout 1 -- "Reply with exactly OK" 2>&1) \
  || fail "hc send --wait failed against real omp: $raw"
printf '%s' "$raw" | jq -e '.started == true or .wait.status == "working"' >/dev/null 2>&1 \
  || fail "hc send --wait did not report native started/working proof for real omp: $raw"
pass "hc supervisor: real hc send --wait reports native started/working proof for omp"
wait_for 30 omp_busy \
  || fail "busy_state never reported busy for the real omp turn"
wait_for 120 omp_busy_idle \
  || fail "busy_state never returned idle after the real omp turn"
pass "hc supervisor: real omp busy_state reported busy and then idle"

TMUX_ROOT=$TMP_ROOT/tmux
mkdir -p "$TMUX_ROOT"
export TMUX_TMPDIR=$TMUX_ROOT
TMUX_TMPDIR="$TMUX_ROOT" tmux new-session -d -s fm-afk-smoke-keepalive "sleep 600" \
  || fail "could not start the isolated tmux server keepalive session"

ENTRY=$TMP_ROOT/daemon-entry.sh
cat > "$ENTRY" <<SH
#!/usr/bin/env bash
printf '%s\t%s\n' "\${FM_SUPERVISOR_TARGET-}" "\${FM_SUPERVISOR_BACKEND-}" > "$TMP_ROOT/daemon-env"
export FM_POLL=1 FM_ESCALATE_BATCH_SECS=0 FM_HOUSEKEEPING_TICK=1 FM_SIGNAL_GRACE=1 \\
  FM_HEARTBEAT=999999 FM_HEARTBEAT_SCAN_SECS=999999999 FM_CHECK_INTERVAL=999999 FM_INJECT_CONFIRM_SLEEP=0.3 \\
  FM_INJECT_CONFIRM_RETRIES=5 FM_STALE_ESCALATE_SECS=999999
exec "$ROOT/bin/fm-afk-start.sh"
SH
chmod +x "$ENTRY"

env -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u TMUX -u TMUX_PANE \
  HC_TERMINAL_ID="$ADDR" HC_TERMINAL_SOCKET="$HC_TEST_SOCK" HC_SESSION="$HC_TEST_SES" \
  FM_HOME="$HOME_DIR" FM_TEST_HARNESS=omp FM_TEST_SEAM=1 \
  "$ROOT/bin/fm-afk-launch.sh" enter --words 'smoke away supervision' >/dev/null \
  || fail "away posture entry failed"

start_out=$(env -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u TMUX -u TMUX_PANE \
  HC_TERMINAL_ID="$ADDR" HC_TERMINAL_SOCKET="$HC_TEST_SOCK" HC_SESSION="$HC_TEST_SES" \
  FM_HOME="$HOME_DIR" FM_TEST_HARNESS=omp FM_TEST_SEAM=1 \
  FM_AFK_LAUNCH_ENTRY="$ENTRY" TMUX_TMPDIR="$TMUX_ROOT" \
  "$ROOT/bin/fm-afk-launch.sh" start 2>&1) \
  || fail "away start failed: $start_out"

wait_for 10 test -s "$TMP_ROOT/daemon-env" || fail "daemon wrapper did not record its supervisor env"
IFS=$'\t' read -r daemon_target daemon_backend < "$TMP_ROOT/daemon-env" || true
[ "$daemon_target" = "$TARGET" ] \
  || fail "daemon FM_SUPERVISOR_TARGET should be $TARGET, got '${daemon_target:-}'"
[ "$daemon_backend" = hc ] \
  || fail "daemon FM_SUPERVISOR_BACKEND should be hc, got '${daemon_backend:-}'"

[ -f "$STATE/.afk-daemon-terminal" ] || fail "launcher did not record the daemon terminal"
IFS=$'\t' read -r REC_BACKEND REC_TARGET _ < "$STATE/.afk-daemon-terminal" || true
[ "$REC_BACKEND" = tmux ] || fail "hc captain daemon host should be recorded as tmux, got '${REC_BACKEND:-}'"
[ -n "$REC_TARGET" ] || fail "launcher recorded an empty tmux daemon session"
tmux has-session -t "$REC_TARGET" 2>/dev/null \
  || fail "recorded tmux daemon session '$REC_TARGET' does not exist"
wait_for 10 grep -q 'backend=hc' "$STATE/.supervise-daemon.log" 2>/dev/null \
  || fail "daemon startup log did not record backend=hc: $(cat "$STATE/.supervise-daemon.log" 2>/dev/null)"
grep -F "target=$TARGET" "$STATE/.supervise-daemon.log" >/dev/null \
  || fail "daemon startup log did not record target=$TARGET"
pass "hc supervisor: launcher started a tmux-hosted daemon with FM_SUPERVISOR_BACKEND=hc and FM_SUPERVISOR_TARGET=$TARGET"

wait_for 20 test -s "$STATE/.watch.lock/pid" \
  || fail "daemon watcher did not publish its lock before the trigger"
wait_for 20 test -e "$STATE/.last-watcher-beat" \
  || fail "daemon watcher did not start beating before the trigger"
sleep 1
echo "done: PR https://example.test/pr/300" > "$STATE/fake-c1.status"
digest_seen=0
busy_seen=0
buffer_cleared=0
SESSION_FILE=
for _ in $(seq 1 300); do
  [ "$(fm_backend_busy_state hc "$TARGET")" = busy ] && busy_seen=1
  if [ "$digest_seen" -eq 0 ]; then
    SESSION_FILE=$(grep -R -l -F --include='*.jsonl' 'Supervisor escalate' "$STATE/omp-captain-sessions" 2>/dev/null | head -1 || true)
    [ -n "$SESSION_FILE" ] && digest_seen=1
  fi
  if [ "$digest_seen" -eq 1 ] && [ ! -s "$STATE/.subsuper-escalations" ]; then
    buffer_cleared=1
  fi
  [ "$digest_seen" -eq 1 ] && [ "$busy_seen" -eq 1 ] && [ "$buffer_cleared" -eq 1 ] && break
  sleep 0.2
done
if [ "$busy_seen" -eq 0 ] || [ "$digest_seen" -eq 0 ] || [ "$buffer_cleared" -eq 0 ]; then
  echo "daemon log:" >&2; cat "$STATE/.supervise-daemon.log" >&2 2>/dev/null || true
  echo "watcher stderr:" >&2; cat "$STATE/.supervise-daemon.watcher.err" >&2 2>/dev/null || true
  echo "omp session files:" >&2; find "$STATE/omp-captain-sessions" -maxdepth 2 -type f >&2 2>/dev/null || true
fi
[ "$busy_seen" -eq 1 ] \
  || fail "busy_state never reported busy during the real hc omp turn"
[ "$digest_seen" -eq 1 ] \
  || fail "away escalation digest did not land in the real hc omp session"
grep -F 'away-supervisor' "$SESSION_FILE" >/dev/null \
  || fail "injected hc digest lacked the away-supervisor envelope"
grep -F 'fake-c1.status: done: PR https://example.test/pr/300' "$SESSION_FILE" >/dev/null \
  || fail "injected hc digest lacked the escalated status text"
[ "$buffer_cleared" -eq 1 ] \
  || fail "daemon did not clear its escalation buffer after the hc submit confirmation"
if grep -E 'inject (failed|deferred)' "$STATE/.supervise-daemon.log" >/dev/null; then
  fail "daemon reported an injection failure: $(grep -E 'inject (failed|deferred)' "$STATE/.supervise-daemon.log")"
fi
grep -F "inject delivered via omp extension: target=$TARGET" "$STATE/.supervise-daemon.log" >/dev/null \
  || fail "daemon did not record delivery through the omp extension transport"
pass "hc supervisor: daemon injected the digest into the real hc omp terminal, busy_state reported busy, and the buffer cleared"

stop_out=$(env -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u TMUX -u TMUX_PANE \
  HC_TERMINAL_ID="$ADDR" HC_TERMINAL_SOCKET="$HC_TEST_SOCK" HC_SESSION="$HC_TEST_SES" \
  FM_HOME="$HOME_DIR" FM_TEST_HARNESS=omp FM_TEST_SEAM=1 \
  TMUX_TMPDIR="$TMUX_ROOT" "$ROOT/bin/fm-afk-launch.sh" stop 2>&1) \
  || fail "away stop failed: $stop_out"
[ ! -e "$STATE/.afk-daemon-terminal" ] || fail "return cleanup left the daemon terminal record"
[ ! -e "$STATE/.afk" ] || fail "return cleanup left the away flag"
[ ! -e "$STATE/.afk-contract" ] || fail "return cleanup left the away posture record live"
[ "$(find "$STATE/afk-contracts" -name '*.afk-contract' 2>/dev/null | wc -l | tr -d ' ')" = 1 ] \
  || fail "return cleanup did not archive exactly one away posture record"
if tmux has-session -t "$REC_TARGET" 2>/dev/null; then
  fail "return cleanup left the tmux daemon session '$REC_TARGET' running"
fi
pass "hc supervisor: away return tore down the tmux daemon host, cleared the record and flag, and archived the posture"

fm_backend_kill hc "$TARGET" || fail "could not close the hc captain terminal"
TARGET=
echo FM_TEST_COMPLETE
