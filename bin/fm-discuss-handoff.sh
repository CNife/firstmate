#!/usr/bin/env bash
# fm-discuss-handoff.sh - queue and notify handoffs from /discuss sessions.
#
# Usage:
#   fm-discuss-handoff.sh queue --id <id> --title <title> --kind <kind> --repo <repo> \
#     [--body <text> | --body-file <path>] [--plan-file <path>] [--blocked-by <id>]... \
#     [--report <path>] [--no-wake]
#   fm-discuss-handoff.sh queue --spec <json-file | -> [--no-wake]
#   fm-discuss-handoff.sh notify --id <task-id> [--tag <action>] [--] <message...>
#   fm-discuss-handoff.sh --help
#
# Subcommands:
#   queue   Add one or more Queued tasks via bin/fm-tasks-axi.sh add (never --start).
#           When --plan-file is supplied, copies it to data/<id>/plan.md so no /tmp
#           path leaks into the backlog. Sends ONE summary wake via bin/fm-inbox.sh
#           note for all unblocked tasks (blocked tasks are never woken) and
#           automatically runs `announce <note-id>` on exit code 3.
#   notify  Wake the locked session about an existing task (unblock or supplement)
#           without creating a duplicate task. Generates a unique --request-id
#           with action tag and UTC timestamp so repeated handoffs never replay.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
TASKS_BIN="$SCRIPT_DIR/fm-tasks-axi.sh"
INBOX_BIN="$SCRIPT_DIR/fm-inbox.sh"

die() {
  printf 'fm-discuss-handoff: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
usage:
  fm-discuss-handoff.sh queue --id <id> --title <title> --kind <kind> --repo <repo> [--body <text> | --body-file <path>] [--plan-file <path>] [--blocked-by <id>]... [--report <path>] [--no-wake]
  fm-discuss-handoff.sh queue --spec <json-file | -> [--no-wake]
  fm-discuss-handoff.sh notify --id <task-id> [--tag <action>] [--] <message...>
EOF
}

send_note_with_repair() {
  local req_id=$1
  local text=$2
  local out rc=0 note_id
  out=$("$INBOX_BIN" note --request-id "$req_id" --json -- "$text") || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$out"
    return 0
  fi
  if [ "$rc" -eq 3 ]; then
    note_id=$(printf '%s' "$out" | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("id", ""))
except Exception:
    print("")')
    [ -n "$note_id" ] || die "inbox note saved unannounced (rc=3) but note id could not be parsed: $out"
    "$INBOX_BIN" announce "$note_id"
    return $?
  fi
  printf '%s\n' "$out" >&2
  return "$rc"
}

cmd_queue() {
  local spec_path="" id="" title="" kind="" repo="" body="" body_file="" plan_file="" report=""
  local no_wake=0
  local -a blocked_by=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        printf 'usage: fm-discuss-handoff.sh queue (--spec <json-file|-> | --id <id> --title <title> --kind <kind> --repo <repo> [--body <text>|--body-file <path>] [--plan-file <path>] [--blocked-by <id>]... [--report <path>]) [--no-wake]\n'
        exit 0
        ;;
      --spec) [ "$#" -ge 2 ] || die "--spec requires a path or -"; spec_path=$2; shift 2 ;;
      --id) [ "$#" -ge 2 ] || die "--id requires a value"; id=$2; shift 2 ;;
      --title) [ "$#" -ge 2 ] || die "--title requires a value"; title=$2; shift 2 ;;
      --kind) [ "$#" -ge 2 ] || die "--kind requires a value"; kind=$2; shift 2 ;;
      --repo) [ "$#" -ge 2 ] || die "--repo requires a value"; repo=$2; shift 2 ;;
      --body) [ "$#" -ge 2 ] || die "--body requires a value"; body=$2; shift 2 ;;
      --body-file) [ "$#" -ge 2 ] || die "--body-file requires a path"; body_file=$2; shift 2 ;;
      --plan-file) [ "$#" -ge 2 ] || die "--plan-file requires a path"; plan_file=$2; shift 2 ;;
      --blocked-by) [ "$#" -ge 2 ] || die "--blocked-by requires a task id"; blocked_by+=("$2"); shift 2 ;;
      --report) [ "$#" -ge 2 ] || die "--report requires a path"; report=$2; shift 2 ;;
      --no-wake) no_wake=1; shift ;;
      *) die "unknown option for queue: $1" ;;
    esac
  done

  local payload
  if [ -n "$spec_path" ]; then
    if [ "$spec_path" = "-" ]; then
      payload=$(cat)
    else
      [ -f "$spec_path" ] || die "spec file not found: $spec_path"
      payload=$(cat "$spec_path")
    fi
  else
    [ -n "$id" ] || die "queue requires --id (or --spec)"
    [ -n "$title" ] || die "queue requires --title"
    [ -n "$kind" ] || die "queue requires --kind"
    [ -n "$repo" ] || die "queue requires --repo"
    payload=$(python3 - "$id" "$title" "$kind" "$repo" "$body" "$body_file" "$plan_file" "$report" "${blocked_by[@]}" <<'PY'
import json, sys
item = {
    "id": sys.argv[1],
    "title": sys.argv[2],
    "kind": sys.argv[3],
    "repo": sys.argv[4],
}
if sys.argv[5]:
    item["body"] = sys.argv[5]
if sys.argv[6]:
    item["body_file"] = sys.argv[6]
if sys.argv[7]:
    item["plan_file"] = sys.argv[7]
if sys.argv[8]:
    item["report"] = sys.argv[8]
if len(sys.argv) > 9:
    item["blocked_by"] = sys.argv[9:]
print(json.dumps([item], ensure_ascii=False))
PY
)
  fi

  local wake_info
  wake_info=$(FM_HANDOFF_DATA="$DATA" FM_HANDOFF_TASKS="$TASKS_BIN" python3 - "$payload" <<'PY'
import json, os, shutil, subprocess, sys

data_dir = os.environ["FM_HANDOFF_DATA"]
tasks_bin = os.environ["FM_HANDOFF_TASKS"]
items = json.loads(sys.argv[1])
if not isinstance(items, list) or not items:
    sys.stderr.write("fm-discuss-handoff: spec must be a non-empty JSON array\n")
    sys.exit(1)

unblocked = []
blocked = []
for idx, item in enumerate(items):
    for req in ("id", "title", "kind", "repo"):
        if not item.get(req):
            sys.stderr.write(f"fm-discuss-handoff: item[{idx}] missing required field: {req}\n")
            sys.exit(1)
    tid = str(item["id"])
    if not tid or "/" in tid or "\\" in tid or tid in (".", "..") or ".." in tid:
        sys.stderr.write(f"fm-discuss-handoff: invalid task id: {tid}\n")
        sys.exit(1)
    cmd = [tasks_bin, "add", tid, str(item["title"]), "--kind", str(item["kind"]), "--repo", str(item["repo"])]
    plan_file = item.get("plan_file")
    archived_plan = None
    if plan_file:
        if not os.path.isfile(plan_file):
            sys.stderr.write(f"fm-discuss-handoff: plan file not found: {plan_file}\n")
            sys.exit(1)
        dest_dir = os.path.join(data_dir, tid)
        os.makedirs(dest_dir, exist_ok=True)
        archived_plan = os.path.join(dest_dir, "plan.md")
        if os.path.realpath(plan_file) != os.path.realpath(archived_plan):
            shutil.copyfile(plan_file, archived_plan)
    body = item.get("body")
    body_file = item.get("body_file")
    if body_file:
        cmd.extend(["--body-file", str(body_file)])
    elif body:
        cmd.extend(["--body", str(body)])
    elif archived_plan:
        cmd.extend(["--body-file", archived_plan])
    if item.get("report"):
        cmd.extend(["--report", str(item["report"])])
    deps = item.get("blocked_by") or []
    for dep in deps:
        cmd.extend(["--blocked-by", str(dep)])
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout)
        sys.stderr.write(proc.stderr)
        sys.exit(proc.returncode)
    if deps:
        blocked.append(tid)
    else:
        unblocked.append(tid)

print(json.dumps({"unblocked": unblocked, "blocked": blocked}, ensure_ascii=False))
PY
)

  local unblocked_count blocked_count first_id summary
  unblocked_count=$(printf '%s' "$wake_info" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["unblocked"]))')
  blocked_count=$(printf '%s' "$wake_info" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["blocked"]))')

  if [ "$no_wake" -eq 1 ] || [ "$unblocked_count" -eq 0 ]; then
    printf 'queued: unblocked=%s blocked=%s wake=skipped\n' "$unblocked_count" "$blocked_count"
    return 0
  fi

  first_id=$(printf '%s' "$wake_info" | python3 -c 'import json,sys; print(json.load(sys.stdin)["unblocked"][0])')
  summary=$(printf '%s' "$wake_info" | python3 -c 'import json,sys
d = json.load(sys.stdin)
u = "、".join(d["unblocked"])
msg = f"{u}：船长已表态，请直接派发"
if d["blocked"]:
    blocked_n = len(d["blocked"])
    msg += f"（另有 {blocked_n} 项依赖任务已建件等待解阻）"
print(msg)')

  send_note_with_repair "discuss-${first_id}" "$summary"
}

cmd_notify() {
  local id="" tag="update"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        printf 'usage: fm-discuss-handoff.sh notify --id <task-id> [--tag <action>] [--] <message...>\n'
        exit 0
        ;;
      --id) [ "$#" -ge 2 ] || die "--id requires a task id"; id=$2; shift 2 ;;
      --tag) [ "$#" -ge 2 ] || die "--tag requires a value"; tag=$2; shift 2 ;;
      --) shift; break ;;
      --*) die "unknown option for notify: $1" ;;
      *) break ;;
    esac
  done
  [ -n "$id" ] || die "notify requires --id <task-id>"
  [ "$#" -gt 0 ] || die "notify requires a message"

  local msg ts req_id
  msg="$*"
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  req_id="discuss-${id}-${tag}-${ts}"
  send_note_with_repair "$req_id" "${id}：${msg}"
}

case "${1:-}" in
  -h|--help|help|'')
    usage
    exit 0
    ;;
  queue)
    shift
    cmd_queue "$@"
    ;;
  notify)
    shift
    cmd_notify "$@"
    ;;
  *)
    die "unknown subcommand: $1 (try --help)"
    ;;
esac
