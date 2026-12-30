#!/usr/bin/env bash
# shellcheck disable=SC2016 # single-quoted snippets expand their positional parameters in the child shell
# tests/fm-workplace-ovnfs-hc-live-e2e.test.sh - live end-to-end checks for the
# real ovnfs workplace and real hc task-terminal paths, with no fake ovnfs or
# hc binary anywhere in this suite.
#
# Covered:
#   - a same-name checkout makes a real fm-spawn.sh --backend hc fail before any
#     terminal exists, under FM_HC_KEEP_TASKS=0 and FM_HC_KEEP_TASKS=1;
#   - fm_workplace_new_ovnfs creates a real ovnfs checkout and a real hc terminal
#     starts exactly in that checkout, then both hc and ovnfs cleanup leave no
#     terminal or checkout behind;
#   - a stale fusermount3 EPERM line in an isolated state's serve.log does not
#     turn an ordinary real ovnfs new failure into a fuse-diagnostic report;
#     OVNFS_STATE also selects where the client finds admin.sock, so the
#     isolated state links the running host daemon's sockets into place.
#
# Coverage gap: the transient kernel `fusermount3: mount failed: Operation not
# permitted` bounded retry and the persistent-failure diagnostic branch in
# bin/fm-workplace-lib.sh cannot be reproduced deterministically without a mock
# or root kernel fault injection, so automated integration tests do not cover
# those paths.
#
# The real hc session lives in a lab owned by bin/fm-hc-lab.sh: a unique
# fm-hclab-* HC_SESSION, scratch XDG roots, a pinned FM_HC_SOCKET, and a
# fleet-state tripwire. The captain's own core session is never touched. The
# host ovnfs.service daemon is never stopped or restarted: every checkout check
# uses that running daemon, and the stale-log check redirects only OVNFS_STATE
# to a temporary directory whose serve.log is stale and whose socket links
# point at the host daemon.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/fixtures.sh
. "$ROOT/tests/fixtures.sh"

HC_BIN=${FM_HC_BIN:-}
[ -n "$HC_BIN" ] || HC_BIN=$(command -v herdr-core 2>/dev/null || true)
[ -n "$HC_BIN" ] || HC_BIN=$(command -v hc 2>/dev/null || true)
if [ -z "$HC_BIN" ] || [ ! -x "$HC_BIN" ]; then
  echo "skip: hc not found (install via bin/fm-install-hc.sh or set FM_HC_BIN)"
  exit 0
fi
if ! command -v ovnfs >/dev/null 2>&1; then
  echo "skip: ovnfs not found"
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "skip: jq not found"
  exit 0
fi
if ! ovnfs ls --json >/dev/null 2>&1; then
  echo "skip: ovnfs daemon is not reachable"
  exit 0
fi
export FM_HC_BIN=$HC_BIN

# shellcheck source=tests/hc-test-safety.sh
. "$ROOT/tests/hc-test-safety.sh"

TMP_ROOT=$(fm_test_tmproot fm-workplace-ovnfs-hc)
HC_TEST_SES=$("$ROOT/bin/fm-hc-lab.sh" name ovnfs)

REAL_HOME=$HOME
TEST_NAMES=()
HC_TORN_DOWN=0

cleanup_all() {
  local rc=$? name remaining
  trap - EXIT
  for name in ${TEST_NAMES[@]+"${TEST_NAMES[@]}"}; do
    [ -n "$name" ] || continue
    if ovnfs ls --json 2>/dev/null | jq -e --arg n "$name" \
      '.checkouts[]? | select(.name == $n)' >/dev/null 2>&1; then
      ovnfs rm "$name" --force >/dev/null 2>&1 || true
    fi
  done
  if [ "$HC_TORN_DOWN" != 1 ]; then
    hc_test_safe_teardown "$ROOT" "$HC_TEST_SES" || rc=1
  fi
  fm_test_cleanup
  exit "$rc"
}
trap cleanup_all EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

"$ROOT/bin/fm-hc-lab.sh" provision "$HC_TEST_SES" \
  || fail "hc lab could not provision with ${HC_BIN:-no binary}"
HC_TEST_SOCK=$("$ROOT/bin/fm-hc-lab.sh" socket "$HC_TEST_SES")
[ -n "$HC_TEST_SOCK" ] || fail "hc lab provisioned without a socket"
hc_test_refuse_if_unsafe "$HC_TEST_SES" \
  || fail "provisioned session '$HC_TEST_SES' does not satisfy the lab safety contract"

HC_LAB_DIR=$(hc_test_lab_dir)/$HC_TEST_SES
export HC_SESSION=$HC_TEST_SES FM_HC_SOCKET=$HC_TEST_SOCK
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE HC_SOCKET

CASE_DIR=$TMP_ROOT/case
FM_HOME_DIR=$CASE_DIR/home
PROJECT_DIR=$CASE_DIR/project
FAKEBIN=$(fm_test_make_spawn_fakebin "$CASE_DIR/fake")
mkdir -p "$FM_HOME_DIR/config" "$FM_HOME_DIR/state" "$FM_HOME_DIR/data" "$FM_HOME_DIR/projects"
printf 'codex\n' > "$FM_HOME_DIR/config/crew-harness"
fm_git_init_commit "$PROJECT_DIR"
PROJECT_REAL=$(cd "$PROJECT_DIR" && pwd -P)
BASE_REV=$(git -C "$PROJECT_REAL" rev-parse HEAD)
BASE_ID="ovnfs-live-$$-$RANDOM"
EXISTS_ID="$BASE_ID-exists"
OK_ID="$BASE_ID-ok"
STALE_ID="$BASE_ID-stale"

lab_terminals() {
  "$ROOT/bin/fm-hc-lab.sh" run "$HC_TEST_SES" ls --json | jq -r '.terminals | length'
}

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

run_spawn_hc() {
  local keep=$1
  FM_HOME="$FM_HOME_DIR" FM_CONFIG_OVERRIDE="$FM_HOME_DIR/config" \
    FM_STATE_OVERRIDE="$FM_HOME_DIR/state" FM_DATA_OVERRIDE="$FM_HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$FM_HOME_DIR/projects" FM_SPAWN_NO_GUARD=1 \
    FM_FAKE_PANE_PATH="$PROJECT_REAL" TMUX="${TMUX:-fake,1,0}" \
    HOME="$REAL_HOME" FM_HC_KEEP_TASKS="$keep" PATH="$FAKEBIN:$PATH" \
    "$ROOT/bin/fm-spawn.sh" "$EXISTS_ID" "$PROJECT_REAL" \
    --backend hc --mode local-only --yolo off 2>&1
}

# Scenario 1: same-name checkout exists; real spawn must fail before terminal.
TEST_NAMES+=("$EXISTS_ID")
pre_path=$(ovnfs new --name "$EXISTS_ID" --rev "$BASE_REV" "$PROJECT_REAL") \
  || fail "could not pre-create the real ovnfs checkout $EXISTS_ID"
[ -d "$pre_path" ] || fail "pre-created ovnfs checkout path is not a directory: $pre_path"
for keep in 0 1; do
  fm_test_spawn_brief "$FM_HOME_DIR" "$EXISTS_ID"
  rc=0
  out=$(run_spawn_hc "$keep") || rc=$?
  [ "$rc" -ne 0 ] || fail "keep=$keep: spawn succeeded although checkout $EXISTS_ID already exists: $out"
  assert_contains "$out" "exists: checkout $EXISTS_ID already exists" \
    "keep=$keep: spawn did not preserve the real ovnfs duplicate-checkout error"
  assert_contains "$out" "ovnfs new failed" \
    "keep=$keep: spawn failure did not name ovnfs new"
  count=$(lab_terminals) || fail "keep=$keep: could not list lab terminals"
  [ "$count" = 0 ] || fail "keep=$keep: spawn created $count terminal(s) before refusing the existing checkout"
done
pass "real hc spawn refuses a same-name checkout with zero terminals (keep=0 and keep=1)"
ovnfs rm "$EXISTS_ID" --force \
  || fail "real ovnfs rm failed for pre-created $EXISTS_ID"
# shellcheck disable=SC2329 # invoked indirectly by wait_for
pre_checkout_gone() { [ ! -e "$pre_path" ]; }
wait_for 10 pre_checkout_gone || fail "ovnfs rm left checkout directory $pre_path behind"

# Scenario 2: real fm_workplace_new_ovnfs + real hc terminal at the checkout,
# then hc and ovnfs cleanup leave nothing behind.
TEST_NAMES+=("$OK_ID")
wt=$(env FM_HOME="$FM_HOME_DIR" \
  FM_CONFIG_OVERRIDE="$FM_HOME_DIR/config" HOME="$REAL_HOME" \
  /usr/bin/bash -c '. "$1"; fm_workplace_new_ovnfs "$2" "$3" "$4"' \
  _ "$ROOT/bin/fm-workplace-lib.sh" "$PROJECT_REAL" "$OK_ID" "$BASE_REV") \
  || fail "fm_workplace_new_ovnfs failed for $OK_ID"
[ -d "$wt" ] || fail "fm_workplace_new_ovnfs did not create $wt"
[ -f "$wt/README.md" ] || fail "new checkout $wt lacks the project README.md"
cmp -s "$PROJECT_REAL/README.md" "$wt/README.md" \
  || fail "new checkout $wt does not carry the base commit's README.md"
WT_REAL=$(cd "$wt" && pwd -P)
[ "$WT_REAL" != "$PROJECT_REAL" ] || fail "new checkout resolved to the primary checkout"

export FM_HOME="$FM_HOME_DIR" FM_CONFIG_OVERRIDE="$FM_HOME_DIR/config"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source hc || fail "could not source the hc adapter"
OK_LABEL="fm-ovnfs-live-ok"
ADDR=$(fm_backend_hc_create_task "$HC_TEST_SES" "$OK_LABEL" "$WT_REAL" "$PROJECT_REAL") \
  || fail "real hc create_task failed in $WT_REAL"
TARGET="$HC_TEST_SES:$ADDR"
fm_backend_target_exists hc "$TARGET" "$OK_LABEL" \
  || fail "real hc terminal $TARGET does not exist under label $OK_LABEL"
# shellcheck disable=SC2329 # invoked indirectly by wait_for
path_matches() {
  [ "$(fm_backend_hc_current_path "$TARGET" "$OK_LABEL")" = "$WT_REAL" ]
}
wait_for 10 path_matches \
  || fail "real hc terminal cwd was '$(fm_backend_hc_current_path "$TARGET" "$OK_LABEL")', expected '$WT_REAL'"
fm_backend_kill hc "$TARGET" || fail "could not close real hc terminal $TARGET"
[ "$(fm_backend_agent_state hc "$TARGET")" = missing ] \
  || fail "closed hc terminal $TARGET still reports a state"
[ "$(lab_terminals)" = 0 ] || fail "hc cleanup left a terminal in the lab session"

ovnfs rm "$OK_ID" --force \
  || fail "real ovnfs rm failed for $OK_ID"
# shellcheck disable=SC2329 # invoked indirectly by wait_for
checkout_gone() { [ ! -e "$WT_REAL" ]; }
wait_for 10 checkout_gone || fail "ovnfs rm left checkout directory $WT_REAL behind"
[ "$(ovnfs ls --json | jq -r --arg n "$OK_ID" '[.checkouts[]? | select(.name == $n)] | length')" = 0 ] \
  || fail "ovnfs rm left checkout $OK_ID registered"
pass "real ovnfs checkout and hc terminal share the exact checkout cwd and clean up completely"

# Scenario 3: isolated real ovnfs state carrying an old serve.log fuse line must
# not misdiagnose a fresh non-fuse failure. OVNFS_STATE does affect where the
# client looks for admin.sock, so the isolated state links the host daemon's
# sockets beside its stale serve.log; the host daemon and its log stay untouched.
HOST_OVNFS_STATE=${OVNFS_STATE:-${XDG_STATE_HOME:-$REAL_HOME/.local/state}/ovnfs}
[ -S "$HOST_OVNFS_STATE/admin.sock" ] \
  || fail "host ovnfs admin.sock not found at $HOST_OVNFS_STATE/admin.sock"
STALE_STATE="$CASE_DIR/stale-state"
mkdir -p "$STALE_STATE"
printf '%s\n' 'fusermount3: mount failed: Operation not permitted' > "$STALE_STATE/serve.log"
ln -s "$HOST_OVNFS_STATE/admin.sock" "$STALE_STATE/admin.sock"
[ ! -S "$HOST_OVNFS_STATE/link.sock" ] || ln -s "$HOST_OVNFS_STATE/link.sock" "$STALE_STATE/link.sock"
TEST_NAMES+=("$STALE_ID")
pre_path=$(ovnfs new --name "$STALE_ID" --rev "$BASE_REV" "$PROJECT_REAL") \
  || fail "could not pre-create $STALE_ID on the host ovnfs daemon"
[ -d "$pre_path" ] || fail "pre-created checkout path is not a directory: $pre_path"
grep -Fq 'fusermount3: mount failed: Operation not permitted' "$STALE_STATE/serve.log" \
  || fail "isolated serve.log lost its seeded stale fuse line"
rc=0
out=$(OVNFS_STATE="$STALE_STATE" \
  FM_HOME="$FM_HOME_DIR" FM_CONFIG_OVERRIDE="$FM_HOME_DIR/config" HOME="$REAL_HOME" \
  FM_WORKPLACE_OVNFS_RETRY_BACKOFF=0 \
  /usr/bin/bash -c '. "$1"; fm_workplace_new_ovnfs "$2" "$3" "$4"' \
  _ "$ROOT/bin/fm-workplace-lib.sh" "$PROJECT_REAL" "$STALE_ID" "$BASE_REV" 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "real ovnfs new unexpectedly succeeded for existing checkout $STALE_ID"
assert_contains "$out" "exists: checkout $STALE_ID already exists" \
  "stale-log failure did not preserve the real ovnfs error"
assert_contains "$out" "ovnfs new failed" "stale-log failure did not explain itself"
assert_not_contains "$out" "findmnt -T" \
  "stale serve.log fuse line made a non-fuse failure print fuse diagnostics"
assert_not_contains "$out" "diagnostic: fusermount3 EPERM persisted" \
  "stale serve.log fuse line made a non-fuse failure print the EPERM diagnostic"
ovnfs rm "$STALE_ID" --force || fail "real ovnfs rm failed for pre-created $STALE_ID"
# shellcheck disable=SC2329 # invoked indirectly by wait_for
stale_checkout_gone() { [ ! -e "$pre_path" ]; }
wait_for 10 stale_checkout_gone || fail "ovnfs rm left checkout directory $pre_path behind"
pass "stale serve.log fuse line does not misdiagnose a real non-fuse ovnfs failure"

# Final cleanup verification: no host test checkouts, no lab terminals, and no
# surviving isolated hc processes or lab directory.
for name in ${TEST_NAMES[@]+"${TEST_NAMES[@]}"}; do
  [ "$(ovnfs ls --json | jq -r --arg n "$name" '[.checkouts[]? | select(.name == $n)] | length')" = 0 ] \
    || fail "host ovnfs still lists test checkout $name"
done
[ "$(lab_terminals)" = 0 ] || fail "lab session still holds terminals before teardown"
HC_TORN_DOWN=1
hc_test_safe_teardown "$ROOT" "$HC_TEST_SES" || fail "hc lab teardown failed for $HC_TEST_SES"
[ ! -e "$HC_LAB_DIR" ] || fail "hc lab directory survived teardown: $HC_LAB_DIR"
[ ! -e "$HC_TEST_SOCK" ] || fail "hc lab socket survived teardown: $HC_TEST_SOCK"
unset HC_SESSION FM_HC_SOCKET
# shellcheck disable=SC2009 # the match is on the process ENVIRONMENT (HC_SESSION), which pgrep -f cannot read.
remaining=$(ps ewwax -o pid=,command= 2>/dev/null \
  | grep -E "(^|[[:space:]])HC_SESSION=${HC_TEST_SES}([[:space:]]|$)" || true)
[ -z "$remaining" ] || fail "isolated hc session processes survived teardown: $remaining"
ovnfs ls --json >/dev/null 2>&1 \
  || fail "host ovnfs daemon stopped responding after the test"
pass "live cleanup leaves no test checkout, hc terminal, socket, lab dir, or session process"
echo FM_TEST_COMPLETE
