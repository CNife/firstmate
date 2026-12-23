#!/usr/bin/env bash
# tests/fm-discuss-handoff.test.sh - end-to-end tests for bin/fm-discuss-handoff.sh.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-discuss-handoff)
HANDOFF_BIN="$ROOT/bin/fm-discuss-handoff.sh"
INBOX_BIN="$ROOT/bin/fm-inbox.sh"
TASKS_BIN="$ROOT/bin/fm-tasks-axi.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  cat > "$home/data/backlog.md" <<'EOF'
# Backlog

## In flight

## Queued

## Done
EOF
  printf '%s\n' "$home"
}

run_in_home() {
  local home=$1
  local bin=$2
  shift 2
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$bin" "$@"
}

# 1. --help exits 0 on root and subcommands
for args in "--help" "queue --help" "notify --help"; do
  rc=0
  # shellcheck disable=SC2086
  out=$("$HANDOFF_BIN" $args 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-discuss-handoff.sh $args exits 0"
  assert_contains "$out" "usage:" "fm-discuss-handoff.sh $args prints usage"
done

# 2. queue single task with --plan-file archives plan to data/<id>/plan.md and sends one wake
home=$(make_home single-queue)
plan_src="$TMP_ROOT/sample-plan.md"
printf '# Plan\n\n由 /discuss 会话建件，派发与归档由持锁会话完成。\n' > "$plan_src"

out=$(run_in_home "$home" "$HANDOFF_BIN" queue \
  --id demo-task \
  --title "Demo task" \
  --kind ship \
  --repo demo-repo \
  --plan-file "$plan_src") || fail "single queue failed: $out"

assert_present "$home/data/demo-task/plan.md" "plan file archived to data/<id>/plan.md"
show_out=$(run_in_home "$home" "$TASKS_BIN" show demo-task) || fail "show demo-task failed"
assert_contains "$show_out" "state: queued" "demo-task is queued"

receipts=$(run_in_home "$home" "$INBOX_BIN" receipts --all-pending) || fail "receipts failed"
pending_cnt=$(printf '%s' "$receipts" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["pending"]))')
assert_equals "1" "$pending_cnt" "single queue creates exactly one inbox note"

# 3. queue --spec with blocked + unblocked tasks sends ONE summary wake for unblocked tasks only
home_batch=$(make_home batch-queue)
run_in_home "$home_batch" "$HANDOFF_BIN" queue --spec - <<'JSON' >/dev/null || fail "batch queue failed"
[
  {
    "id": "deploy-main",
    "title": "Deploy main",
    "kind": "scout",
    "repo": "ops",
    "body": "由 /discuss 会话建件，派发与归档由持锁会话完成。"
  },
  {
    "id": "sync-template",
    "title": "Sync template",
    "kind": "ship",
    "repo": "gateway",
    "blocked_by": ["deploy-main"],
    "body": "由 /discuss 会话建件，派发与归档由持锁会话完成。"
  }
]
JSON

batch_receipts=$(run_in_home "$home_batch" "$INBOX_BIN" receipts --all-pending) || fail "batch receipts failed"
batch_cnt=$(printf '%s' "$batch_receipts" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["pending"]))')
assert_equals "1" "$batch_cnt" "batch queue with blocked task sends one summary wake"
batch_summary=$(printf '%s' "$batch_receipts" | python3 -c 'import json,sys; p=json.load(sys.stdin)["pending"][0]; print(p.get("summary") or p.get("body") or p.get("text") or "")')
assert_contains "$batch_summary" "deploy-main：船长已表态，请直接派发" "summary names unblocked task"
assert_contains "$batch_summary" "1 项依赖任务已建件等待解阻" "summary notes blocked task count"

# 4. notify on existing task generates unique request-id and does not replay
out_n1=$(run_in_home "$home_batch" "$HANDOFF_BIN" notify --id deploy-main --tag unblock -- "上游已连通，请解除等待并直接派发") || fail "notify failed: $out_n1"
assert_contains "$out_n1" '"outcome":"created"' "notify creates a new note"
assert_contains "$out_n1" '"request_id":"discuss-deploy-main-unblock-' "notify generates unique request_id with tag"
batch_receipts2=$(run_in_home "$home_batch" "$INBOX_BIN" receipts --all-pending) || fail "batch receipts 2 failed"
batch_cnt2=$(printf '%s' "$batch_receipts2" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["pending"]))')
assert_equals "2" "$batch_cnt2" "notify adds a new note instead of replaying queue note"

pass "fm-discuss-handoff queue, batch summary wake, plan archival, and notify work"
