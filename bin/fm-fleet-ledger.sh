#!/usr/bin/env bash
# fm-fleet-ledger.sh - append records to the opt-in fleet activity ledger.
#
# docs/fleet-ledger.md owns the public record contract (file, events, fields,
# limits). This header owns only the writer mechanics.
#
# Off by default. Every producer guards its call with one file test on the
# home's config/fleet-ledger flag, so while the flag is absent this script is
# never run. It repeats that test so a direct invocation writes nothing.
#
# Producers:
#   bin/fm-brief.sh              appended (in every worker's status command,
#                                right after its unchanged plain append)
#   bin/fm-spawn.sh              dispatched (fresh spawns only, never relaunch)
#   bin/fm-watch.sh              capture, once per poll cycle
#   bin/fm-pr-check.sh           pr_ready (a PR registered for review, not the
#                                merge-time re-record from bin/fm-pr-merge.sh)
#   bin/fm-merge-outcome-lib.sh  merged ... pr (a recorded PR merge)
#   bin/fm-merge-local.sh        merged ... local (a local-only landing)
#   bin/fm-teardown.sh           cleaned_up
#
# Usage:
#   fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model>
#   fm-fleet-ledger.sh pr_ready <task> <url>
#   fm-fleet-ledger.sh merged <task> pr <url>
#   fm-fleet-ledger.sh merged <task> local
#   fm-fleet-ledger.sh cleaned_up <task>
#   fm-fleet-ledger.sh capture
#   fm-fleet-ledger.sh appended <config> <state>/<task>.status
#
# capture appends one task.status record for every complete (newline-ended)
# line added to a state/<task>.status log since that task's byte offset in
# state/.<task>.fleet-ledger-offset. An absent offset reads from byte 0, and a
# log shorter than its offset is re-read from byte 0. A partial last line waits
# for a later capture. Records are appended before the offset is saved, so an
# interrupted capture repeats records rather than losing them. Without any
# grown log, capture returns after one size listing and sources nothing.
# appended captures only that task, so a worker's status line is recorded as
# soon as the worker writes it; the byte offset keeps the per-poll capture from
# recording it again. Its arguments name the home, because a worker has no
# firstmate environment: the flag lives in <config> and the state directory is
# the status file's directory.
# pr_ready, merged, and cleaned_up first capture their own task, so its status
# records precede them. cleaned_up then deletes the task's offset, because teardown
# retires that status log right after. dispatched deletes any leftover offset
# so a reused task id starts at byte 0 of its fresh log.
# pr_ready and merged also project the task's status-declared gates: the
# captured prefix of state/<task>.status is folded into the record's `gate`
# member, so what a task waited on and for how long is readable without the
# log. Their `pr`/`pr_url` pair carries the same URL under both documented
# names. docs/fleet-ledger.md owns those fields and their semantics.
# Every write holds state/.fleet-ledger.lock.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, and FM_CONFIG_OVERRIDE resolve the
# home exactly as the other bin/ scripts do.
#
# Exit status: 0 on success or when off, 2 on a usage error, 1 when a record
# could not be written. Producers ignore a failure so it never changes theirs.
set -u
# Byte semantics for offsets and lengths; jq still reads the text as UTF-8.
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LEDGER="$STATE/fleet-ledger.jsonl"
LOCK="$STATE/.fleet-ledger.lock"
TEXT_MAX_CHARS=2000

usage() {
  echo "usage: fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model> | pr_ready <task> <url> | merged <task> pr <url> | merged <task> local | cleaned_up <task> | capture | appended <config> <state>/<task>.status" >&2
  exit 2
}

task_ok() {
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

cmd=${1:-}
case "$cmd" in
  dispatched) { [ "$#" -eq 6 ] && task_ok "$2"; } || usage ;;
  pr_ready) { [ "$#" -eq 3 ] && task_ok "$2" && [ -n "$3" ]; } || usage ;;
  merged)
    task_ok "${2:-}" || usage
    case "$#:${3:-}" in 4:pr) [ -n "$4" ] || usage ;; 3:local) ;; *) usage ;; esac
    ;;
  cleaned_up) { [ "$#" -eq 2 ] && task_ok "$2"; } || usage ;;
  capture) [ "$#" -eq 1 ] || usage ;;
  appended)
    [ "$#" -eq 3 ] && [ -n "$2" ] || usage
    case "$3" in /*/*.status) ;; *) usage ;; esac
    APPENDED_TASK=${3##*/}
    APPENDED_TASK=${APPENDED_TASK%.status}
    task_ok "$APPENDED_TASK" || usage
    CONFIG=$2
    STATE=${3%/*}
    LEDGER="$STATE/fleet-ledger.jsonl"
    LOCK="$STATE/.fleet-ledger.lock"
    ;;
  *) usage ;;
esac

[ -e "$CONFIG/fleet-ledger" ] || exit 0
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 1

offset_path() { printf '%s/.%s.fleet-ledger-offset' "$STATE" "$1"; }

read_offset() { # <task> <out-var>: saved byte offset, 0 when absent or malformed
  local value=0
  { IFS= read -r value < "$STATE/.$1.fleet-ledger-offset"; } 2>/dev/null || value=0
  case "$value" in ''|*[!0-9]*) value=0 ;; esac
  printf -v "$2" '%s' "$value"
}

# Print "<task>\t<size>" for every status log whose size differs from its
# saved offset, using one wc call for the whole state directory.
grown_logs() {
  local -a logs=()
  local f size path id saved
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    id=${f##*/}
    task_ok "${id%.status}" || continue
    logs+=("$f")
  done
  [ "${#logs[@]}" -gt 0 ] || return 0
  wc -c -- "${logs[@]}" 2>/dev/null | while read -r size path; do
    case "$path" in "$STATE"/*.status) ;; *) continue ;; esac
    id=${path##*/}
    id=${id%.status}
    read_offset "$id" saved
    [ "$size" = "$saved" ] || printf '%s\t%s\n' "$id" "$size"
  done
}

LIBS_LOADED=0
load_libs() {
  [ "$LIBS_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  LIBS_LOADED=1
}

# append <event> <task> <jq-object-of-extra-members> [jq --arg pairs...]
append() {
  local event=$1 task=$2 extra=$3 line
  shift 3
  line=$(jq -cn --arg event "$event" --arg task "$task" "$@" \
    "def n: if . == \"\" then null else . end; {v: 1, ts: (now | floor), event: \$event, task: \$task} + ($extra)") \
    || return 1
  printf '%s\n' "$line" >> "$LEDGER"
}

# The status-line grammar belongs to bin/fm-classify-lib.sh; this only projects it.
append_status() { # <task> <status-line>
  local task=$1 line=$2 verb key text
  status_line_verb "$line" verb
  case "$verb" in [a-z]*) case "$verb" in *[!a-z-]*) verb='' ;; esac ;; *) verb='' ;; esac
  key=$(_fm_decision_key "$line" 2>/dev/null) || key=''
  [ "$key" != default ] || key=''
  text=${line#*:}
  append task.status "$task" \
    "{state: (\$state | n), key: (\$key | n), text: \$text[0:$TEXT_MAX_CHARS]}" \
    --arg state "$verb" --arg key "$key" --arg text "$text"
}

# Project one task's status-declared gates into the record's `gate` member.
# Reads only the captured prefix of the task's status log, so status_bytes
# names exactly the bytes folded here. A gate opens on needs-decision, blocked,
# paused, or captain-held, and closes on resolved, working, done, or failed; a
# declaration that names a different gate closes the previous one at the same
# moment, so gate spans never overlap or double-count.
gate_projection() { # <task> -> one jq object; caller holds the lock and captured the task
  local task=$1 offset=0 log data='' line verb key at bytes=0
  local state='' gkey='' start='' rows=''
  local resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  local held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  local paused=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  log="$STATE/$task.status"
  read_offset "$task" offset
  if [ -f "$log" ] && [ ! -L "$log" ] && [ "$offset" -gt 0 ]; then
    data=$(head -c "$offset" -- "$log") || return 1
    bytes=$offset
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *:*|*\[key=\]*) ;; *) continue ;; esac
    status_line_verb "$line" verb
    case "$verb" in
      "$resolve"|working|done|failed)
        if [ -n "$state" ]; then
          at=$(status_line_at_epoch "$line" 2>/dev/null) || at=''
          rows+="C"$'\t'"$state"$'\t'"$gkey"$'\t'"$start"$'\t'"$at"$'\n'
          state='' gkey='' start=''
        fi
        continue
        ;;
      needs-decision|blocked|"$paused"|"$held") ;;
      *) continue ;;
    esac
    key=$(_fm_decision_key "$line" '' 2>/dev/null) || key=''
    if [ "$state" = "$verb" ] && [ "$gkey" = "$key" ]; then
      if [ -z "$start" ]; then
        at=$(status_line_at_epoch "$line" 2>/dev/null) || at=''
        start=$at
      fi
      continue
    fi
    at=$(status_line_at_epoch "$line" 2>/dev/null) || at=''
    if [ -n "$state" ]; then
      rows+="C"$'\t'"$state"$'\t'"$gkey"$'\t'"$start"$'\t'"$at"$'\n'
    fi
    state=$verb gkey=$key start=$at
  done <<< "$data"
  [ -z "$state" ] || rows+="O"$'\t'"$state"$'\t'"$gkey"$'\t'"$start"$'\n'
  # shellcheck disable=SC2016 # $names below are jq variables, not shell ones.
  printf '%s' "$rows" | jq -R -n --argjson bytes "$bytes" '
    def s: if . == "" then null else . end;
    def n: s | if . == null then null else tonumber end;
    def span($start; $end):
      if $start != null and $end != null and $end >= $start then $end - $start else null end;
    reduce inputs as $row (
      {status_bytes: $bytes, state: null, key: null, since: null, seconds: null, waits: []};
      ($row | split("\t")) as $f
      | ($f[1] | s) as $state
      | ($f[2] | s) as $key
      | ($f[3] | n) as $start
      | if $f[0] == "C" then
          ($f[4] | n) as $end
          | .waits += [{state: $state, key: $key, start: $start, end: $end, seconds: span($start; $end)}]
        elif $f[0] == "O" then
          .state = $state | .key = $key | .since = $start
        else . end
    )
    | .seconds = (if .since == null then null else ((now | floor) - .since) as $age | if $age < 0 then 0 else $age end end)
  '
}

capture_task() { # <task>; caller holds the lock
  local task=$1 log offset data complete tail line saved
  log="$STATE/$task.status"
  saved=$(offset_path "$task")
  [ -f "$log" ] && [ ! -L "$log" ] || return 0
  read_offset "$task" offset
  data=$(wc -c < "$log") || return 1
  data=${data//[[:space:]]/}
  [ "$data" -ge "$offset" ] || offset=0
  [ "$data" -gt "$offset" ] || return 0
  # The trailing x keeps a final newline that command substitution would strip.
  data=$(tail -c "+$((offset + 1))" "$log"; printf x) || return 1
  data=${data%x}
  tail=${data##*$'\n'}
  complete=${data%"$tail"}
  [ -n "$complete" ] || return 0
  while IFS= read -r line; do
    [ -n "${line//[[:space:]]/}" ] || continue
    append_status "$task" "$line" || return 1
  done <<< "${complete%$'\n'}"
  offset=$((offset + ${#complete}))
  printf '%s\n' "$offset" > "$saved.tmp" && mv -f "$saved.tmp" "$saved"
}

if [ "$cmd" = capture ]; then
  grown=$(grown_logs) || exit 1
  [ -n "$grown" ] || exit 0
fi

load_libs || exit 1
fm_lock_acquire_wait "$LOCK" || exit 1
trap 'fm_lock_release "$LOCK"' EXIT
rc=0
# shellcheck disable=SC2016 # $names below are jq variables, not shell ones.
case "$cmd" in
  capture)
    while IFS=$'\t' read -r task _; do
      capture_task "$task" || rc=1
    done <<< "$grown"
    ;;
  appended)
    capture_task "$APPENDED_TASK" || rc=1
    # shellcheck source=bin/fm-watch-doorbell.sh
    . "$SCRIPT_DIR/fm-watch-doorbell.sh"
    fm_watcher_ring_doorbell "$STATE" "$CONFIG" >/dev/null 2>&1 || true
    ;;
  dispatched)
    rm -f -- "$(offset_path "$2")"
    append task.dispatched "$2" \
      '{kind: ($kind | n), project: ($project | n), harness: ($harness | n), model: ($model | n)}' \
      --arg kind "$3" --arg project "$4" --arg harness "$5" --arg model "$6" || rc=1
    ;;
  pr_ready)
    capture_task "$2" || rc=1
    if gate=$(gate_projection "$2") && [ -n "$gate" ]; then
      append task.pr_ready "$2" '{pr: $pr, pr_url: $pr, gate: $gate}' \
        --arg pr "$3" --argjson gate "$gate" || rc=1
    else
      rc=1
    fi
    ;;
  merged)
    capture_task "$2" || rc=1
    if ! gate=$(gate_projection "$2") || [ -z "$gate" ]; then
      rc=1
    elif [ "$3" = pr ]; then
      append task.merged "$2" '{via: "pr", pr: $pr, pr_url: $pr, gate: $gate}' \
        --arg pr "$4" --argjson gate "$gate" || rc=1
    else
      append task.merged "$2" '{via: "local", gate: $gate}' --argjson gate "$gate" || rc=1
    fi
    ;;
  cleaned_up)
    capture_task "$2" || rc=1
    append task.cleaned_up "$2" '{}' || rc=1
    [ "$rc" -ne 0 ] || rm -f -- "$(offset_path "$2")"
    ;;
esac
[ "$rc" -eq 0 ] || echo "fm-fleet-ledger: could not record $cmd${2:+ for $2}; the ledger may be missing records" >&2
exit "$rc"
