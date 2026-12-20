#!/usr/bin/env bash
# bin/backends/hc.sh - the herdr-core (`hc`) session-provider adapter (EXPERIMENTAL).
#
# herdr-core is the terminal core under Herdr.app: a per-user daemon that keeps
# terminals alive and answers a JSON CLI (`hc run|get|ls|read|send|keys|kill|rm`).
# It is not Herdr 1 (`herdr`, bin/backends/herdr.sh); the two share no socket,
# no id space, and no CLI. Like tmux, hc is a session provider ONLY: the
# worktree provider stays treehouse. docs/hc-backend.md owns the
# user-facing mechanics and limits; this header owns the adapter's design.
# Sourced only through bin/fm-backend.sh's fm_backend_source in normal
# operation; the unit tests source it directly.
#
# docs/hc-backend.md "Runtime auto-detection" owns selection; an open app
# window alone never selects hc. fm_backend_detect owns the check order.
#
# Target string shape: "<session>:<address>". <session> is the hc session the
# terminal lives in (HC_SESSION at spawn time, `default` when unset) and
# <address> is hc's own terminal address (`t7`). Every call re-exports exactly
# that HC_SESSION, so a target keeps naming the core it was created on even when
# the caller's ambient HC_SESSION differs. Measured on hc 0.1.13: HC_SESSION
# wins over an inherited HC_TERMINAL_SOCKET, so a firstmate running inside an hc
# terminal still reaches the recorded core.
#
# Identity: each task terminal carries the labels firstmate.task=<window-label>
# and firstmate.home=<hometag> (bin/fm-backend-hometag-lib.sh). Operations that
# receive an expected label refuse a terminal whose labels do not match, so a
# recorded address can never steer input into another home's terminal. hc
# names are not used: they allow only 1-32 of [a-z0-9_-], narrower than task ids.
#
# Visibility in Herdr.app: the app shows a terminal that carries
# herdr.space=<id> and herdr.tab=<id> labels, and an unknown id becomes a new
# space or tab. create_task sets herdr.space from FM_HC_SPACE when pinned,
# from config/hc-spaces `project` when selected, else from firstmate's own
# $HC_TERMINAL_ID terminal's herdr.space when its core record carries one,
# else fm-<hometag>, with one tab each. Firstmate never names a space: an
# unnamed space is called after its first terminal's live repo, which a
# per-project space makes the project's name. herdr.tab is the app-side tab
# id, and create_task renames that tab to "FM <task>" with bounded retries
# when firstmate itself runs in a projected terminal - only that case proves
# an app is showing this core - because hc re-forces its generated `where`
# label's second field to a tab index. The local `herdr-app do tab.rename`
# call is the fast path; when the app is absent from this host, refuses the
# connection, or fails, the rename is written into the core's `herdr-app`
# document over `hc connect` instead, because a remote app adopts the labeled
# terminal into that document and renders its tab name from it.
#
# Measured limits on hc 0.1.13 and 0.1.14 (docs/hc-backend.md "Limits"):
#   - `hc send` always presses Enter after pasting. There is no paste without
#     submit, so hc cannot type without submitting. `hc send --wait` reports
#     the turn the send started natively, which is what send_text_submit reads.
#   - hc reports one foreground process per terminal (`foreground` in
#     `hc get`), not a process group; when that process is a launcher,
#     agent_state also reads the rest of its process group from local `ps`.
#   - hc has no event push this adapter consumes; supervision polls like tmux.
#
# Binary gate: FM_HC_BIN wins, else `herdr-core`, else `hc` (the release
# asset's name and its CLI alias). `<bin> --version` must report `hc x.y.z`
# at or above the applicable floor below. container_ensure also checks the
# session's protocol generation through `hello`.

# shellcheck source=bin/fm-backend-hometag-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-backend-hometag-lib.sh"
# shellcheck source=bin/fm-composer-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-composer-lib.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-agent-process-lib.sh"

# The default floor covers the adapter without terminal retention.
FM_BACKEND_HC_MIN_VERSION=0.1.14
FM_BACKEND_HC_KEEP_MIN_VERSION=0.1.15

# The one protocol generation this adapter speaks.
FM_BACKEND_HC_GENERATION=1

# The hc session a new task is created on: the caller's HC_SESSION, else hc's
# own default session name.
fm_backend_hc_session() {
  printf '%s' "${HC_SESSION:-default}"
}

# fm_backend_hc_bin: the resolved herdr-core binary path, or failure. The
# release asset's own name is `herdr-core`; `hc` is its CLI alias. FM_HC_BIN
# wins so tests and the lab can pin a build; version_check still proves the
# resolved file is herdr-core and no other tool.
fm_backend_hc_bin() {
  if [ -n "${FM_HC_BIN:-}" ]; then
    [ -x "$FM_HC_BIN" ] || return 1
    printf '%s' "$FM_HC_BIN"
    return 0
  fi
  command -v herdr-core 2>/dev/null || command -v hc 2>/dev/null
}

# fm_backend_hc_version_check: refuse loudly on a missing, misnamed, or
# older-than-verified binary. `<bin> --version` must print `hc x.y.z`.
fm_backend_hc_version_check() {  # [minimum]
  local minimum=${1:-$FM_BACKEND_HC_MIN_VERSION}
  local bin raw ver major rest minor patch cur min fmaj fmin fpat
  bin=$(fm_backend_hc_bin) || {
    echo "error: backend=hc selected but no 'herdr-core' or 'hc' binary was found on PATH (install Herdr Core per docs/hc-backend.md or set FM_HC_BIN)" >&2
    return 1
  }
  raw=$("$bin" --version 2>/dev/null) \
    || { echo "error: '$bin --version' failed; is herdr-core installed correctly?" >&2; return 1; }
  case "$raw" in
    'hc '[0-9]*.[0-9]*.[0-9]*)
      ver=${raw#hc }
      ver=${ver%%[[:space:]]*}
      ;;
    *)
      echo "error: expected 'hc x.y.z' from '$bin --version' but got '$raw'; refusing to use a binary that is not Herdr Core" >&2
      return 1
      ;;
  esac
  major=${ver%%.*}
  rest=${ver#*.}
  minor=${rest%%.*}
  case "$rest" in
    *.*) patch=${rest#*.} ;;
    *) patch=0 ;;
  esac
  patch=${patch%%[^0-9]*}
  case "$major" in ''|*[!0-9]*) major=0 ;; esac
  case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
  case "$patch" in ''|*[!0-9]*) patch=0 ;; esac
  IFS=. read -r fmaj fmin fpat <<EOF
$minimum
EOF
  cur=$((major * 1000000 + minor * 1000 + patch))
  min=$((fmaj * 1000000 + fmin * 1000 + fpat))
  if [ "$cur" -lt "$min" ]; then
    echo "error: herdr-core $ver is older than the verified minimum $minimum; update herdr-core before using backend=hc" >&2
    return 1
  fi
  return 0
}

# fm_backend_hc_env_run: run the resolved binary with exactly <session>'s env
# pins. Ambient HC_TERMINAL_* routing markers are always stripped. An
# inherited HC_SOCKET is stripped because hc lets it win over HC_SESSION;
# FM_HC_SOCKET is the deliberate pin used by tests and the lab instead.
fm_backend_hc_env_run() {  # <session> <args...>
  local session=$1 bin
  shift
  bin=$(fm_backend_hc_bin) || {
    echo "error: backend=hc selected but no 'herdr-core' or 'hc' binary was found on PATH (install Herdr Core per docs/hc-backend.md or set FM_HC_BIN)" >&2
    return 1
  }
  if [ -n "${FM_HC_SOCKET:-}" ]; then
    env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE \
      HC_SESSION="$session" HC_SOCKET="$FM_HC_SOCKET" "$bin" "$@"
  else
    env -u HC_TERMINAL_ID -u HC_TERMINAL_SOCKET -u HC_SCOPE -u HC_SOCKET \
      HC_SESSION="$session" "$bin" "$@"
  fi
}

# fm_backend_hc_cli: run hc against exactly <session>.
# An invalid or empty session is refused: an empty HC_SESSION would let hc
# fall back to whatever core the caller's environment names. stdin is
# detached so hc never consumes a caller's loop input.
fm_backend_hc_cli() {  # <session> <args...>
  local session=$1
  shift
  fm_backend_hc_atom_valid "$session" || { echo "error: refusing hc session '$session'" >&2; return 1; }
  fm_backend_hc_env_run "$session" "$@" </dev/null
}

fm_backend_hc_atom_valid() {  # <value>
  case "$1" in
    ''|-*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

fm_backend_hc_address_valid() {  # <value>
  case "$1" in
    t*) ;;
    *) return 1 ;;
  esac
  case "${1#t}" in
    ''|*[!0123456789abcdefghijklmnopqrstuvwxyz]*) return 1 ;;
  esac
}

# fm_backend_hc_parse_target: split "<session>:<address>" into
# FM_BACKEND_HC_SESSION and FM_BACKEND_HC_ADDRESS, or return 1.
fm_backend_hc_parse_target() {  # <target>
  local target=${1:-}
  FM_BACKEND_HC_SESSION=
  FM_BACKEND_HC_ADDRESS=
  case "$target" in
    *:*:*|:*|*:) return 1 ;;
    *:*) ;;
    *) return 1 ;;
  esac
  fm_backend_hc_atom_valid "${target%%:*}" || return 1
  fm_backend_hc_address_valid "${target#*:}" || return 1
  FM_BACKEND_HC_SESSION=${target%%:*}
  FM_BACKEND_HC_ADDRESS=${target#*:}
}

# fm_backend_hc_space: the herdr.space id for a new task of <project-dir>.
# FM_HC_SPACE pins one id for every task. Otherwise config/hc-spaces picks:
# absent, empty, or `home` gives <own-space> when non-empty, else
# fm-<hometag>; `project` gives fm-<hometag>-<project>-<hash>: the project
# directory's name with every character outside [A-Za-z0-9._-] replaced by
# `-`, then a short hash of the exact directory name, so names that sanitize
# alike keep apart. `#` comments, blank lines, and surrounding whitespace are
# ignored. Any other value, including more than one value line, is refused,
# so a typo never silently regroups the window.
fm_backend_hc_space() {  # [project-dir] [own-space]
  local project=${1:-} own=${2:-} file mode dir name
  if [ -n "${FM_HC_SPACE:-}" ]; then
    printf '%s' "$FM_HC_SPACE"
    return 0
  fi
  file="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/hc-spaces"
  mode=home
  if [ -f "$file" ]; then
    mode=$(sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$file" 2>/dev/null | awk 'NF')
    [ -n "$mode" ] || mode=home
  fi
  case "$mode" in
    home)
      if [ -n "$own" ]; then
        printf '%s' "$own"
      else
        printf 'fm-%s' "$(fm_backend_hometag)"
      fi
      ;;
    project)
      dir=$(basename -- "${project%/}" 2>/dev/null)
      case "$dir" in ''|.|..|/) echo "error: config/hc-spaces is 'project' but no project directory was given" >&2; return 1 ;; esac
      name=$(printf '%s' "$dir" | LC_ALL=C tr -c 'A-Za-z0-9._-' '-')
      printf 'fm-%s-%s-%s' "$(fm_backend_hometag)" "$name" "$(fm_backend_short_hash "$dir")"
      ;;
    *) echo "error: config/hc-spaces holds '$mode'; expected 'home' or 'project'" >&2; return 1 ;;
  esac
}

fm_backend_hc_scoped_label() {  # <window-label>
  printf '%s-%s' "$(fm_backend_hometag)" "$1"
}

# fm_backend_hc_get: `hc get --json` of the parsed target. Status 3 is hc's
# structured not_found; any other failure is an unreadable core.
fm_backend_hc_get() {  # <target>
  fm_backend_hc_parse_target "$1" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" get --json "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_endpoint_state: classify <target> against a fresh `hc get`.
# Prints exactly one of: ready, finished, absent, foreign, unreadable. A
# terminal is `foreign` when [expected-label] is given and its labels do not
# carry this home's labels for it; `*` accepts any task label of this home.
fm_backend_hc_endpoint_state() {  # <target> [expected-label]
  local target=$1 expected=${2:-} json rc fields state task home
  fm_backend_hc_parse_target "$target" || { printf 'unreadable'; return 0; }
  json=$(fm_backend_hc_get "$target")
  rc=$?
  if [ "$rc" -eq 3 ]; then printf 'absent'; return 0; fi
  [ "$rc" -eq 0 ] || { printf 'unreadable'; return 0; }
  fields=$(printf '%s' "$json" | jq -r '[.state // "", .labels["firstmate.task"] // "", .labels["firstmate.home"] // ""] | @tsv' 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  IFS=$'\t' read -r state task home <<EOF
$fields
EOF
  if [ -n "$expected" ] && { [ "$home" != "$(fm_backend_hometag)" ] \
    || { [ "$expected" = '*' ] && [ -z "$task" ]; } \
    || { [ "$expected" != '*' ] && [ "$task" != "$expected" ]; }; }; then
    printf 'foreign'
    return 0
  fi
  case "$state" in
    live) printf 'ready' ;;
    finished) printf 'finished' ;;
    *) printf 'unreadable' ;;
  esac
}

# Also leaves FM_BACKEND_HC_SESSION/ADDRESS set in the caller's shell, which
# the command-substituted state read above cannot do.
fm_backend_hc_target_ready() {  # <target> [expected-label]
  [ "$(fm_backend_hc_endpoint_state "$1" "${2:-}")" = ready ] && fm_backend_hc_parse_target "$1"
}

# fm_backend_hc_hello: the generation handshake for <session> over `hc
# connect`. Prints the negotiated generation, nothing on failure.
fm_backend_hc_hello() {  # <session>
  local session=$1 out gen
  out=$(printf '{"jsonrpc":"2.0","method":"hello","params":{"generation":%s},"id":1}\n' \
      "$FM_BACKEND_HC_GENERATION" \
    | fm_backend_hc_env_run "$session" connect --session "$session" 2>/dev/null) || return 1
  gen=$(printf '%s' "$out" | jq -r '.result.generation // empty' 2>/dev/null)
  [ -n "$gen" ] || return 1
  printf '%s' "$gen"
}

# fm_backend_hc_container_ensure: prove the binary is herdr-core at the
# verified floor, make sure the session's core answers (hc starts its own
# core on first use) and speaks protocol generation 1, then print the
# session name.
fm_backend_hc_container_ensure() {
  local session gen minimum=$FM_BACKEND_HC_MIN_VERSION
  [ "${FM_HC_KEEP_TASKS:-}" != 1 ] || minimum=$FM_BACKEND_HC_KEEP_MIN_VERSION
  fm_backend_hc_version_check "$minimum" || return 1
  command -v jq >/dev/null 2>&1 \
    || { echo "error: backend=hc selected but 'jq' is not installed (required to parse hc's JSON output)" >&2; return 1; }
  session=$(fm_backend_hc_session)
  fm_backend_hc_atom_valid "$session" || { echo "error: refusing hc session name '$session'" >&2; return 1; }
  fm_backend_hc_cli "$session" server status --json >/dev/null 2>&1 \
    || { echo "error: 'hc server status' failed for session '$session'; is herdr-core installed and startable?" >&2; return 1; }
  gen=$(fm_backend_hc_hello "$session") || {
    echo "error: herdr-core session '$session' did not answer the hello handshake; is the core reachable?" >&2
    return 1
  }
  if [ "$gen" != "$FM_BACKEND_HC_GENERATION" ]; then
    echo "error: herdr-core session '$session' speaks protocol generation '$gen', but this adapter requires generation $FM_BACKEND_HC_GENERATION" >&2
    return 1
  fi
  printf '%s' "$session"
}

# fm_backend_hc_windows_host: true on a native-Windows bash (Git Bash, MSYS2,
# or Cygwin), where hc's own default shell is not bash.
fm_backend_hc_windows_host() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
  esac
  return 1
}

# fm_backend_hc_own_space: the herdr.space of firstmate's own terminal, read
# through the same session/socket pins every adapter call uses. Non-empty is
# the same proof of an app projection that fm_backend_detect_herdr_app_terminal
# uses: the app projects a terminal only when it carries that label. An unset
# HC_TERMINAL_ID, an unreadable record, or a malformed value prints nothing
# and fails, and no caller treats it as an error.
fm_backend_hc_own_space() {  # <session>
  local session=$1 json space
  [ -n "${HC_TERMINAL_ID:-}" ] || return 1
  json=$(fm_backend_hc_cli "$session" get --json "$HC_TERMINAL_ID" 2>/dev/null) || return 1
  space=$(printf '%s' "$json" | jq -r '.labels["herdr.space"] // ""' 2>/dev/null) || return 1
  fm_backend_hc_atom_valid "$space" || return 1
  printf '%s' "$space"
}

# fm_backend_hc_doc_rpc: one JSON-RPC over `hc connect` for <session>, printing
# the response line. The request travels on stdin, so a large document never
# becomes a command argument.
fm_backend_hc_doc_rpc() {  # <session> <request>
  printf '%s\n' "$2" \
    | fm_backend_hc_env_run "$1" connect --session "$1" 2>/dev/null
}

# fm_backend_hc_rename_tab_doc: name <tab-id> in the core's `herdr-app`
# document. A remote app adopts a labeled terminal into that document a second
# or two after it starts, so this waits for the tab to appear within the same
# bounded retries the local path uses, writes the whole document back with the
# version read, and re-reads on a version conflict. Prints nothing; 0 only
# once a read or write proves the name is in place.
fm_backend_hc_rename_tab_doc() {  # <session> <tab-id> <name>
  local session=$1 tab=$2 name=$3 tries=${FM_HC_TAB_RENAME_TRIES:-5} nap=${FM_HC_TAB_RENAME_SLEEP:-0.5}
  local i=0 out value version present current newvalue kind
  case "$tries" in ''|*[!0-9]*) tries=5 ;; esac
  case "$nap" in ''|*[!0-9.]*) nap=0.5 ;; esac
  while [ "$i" -lt "$tries" ]; do
    i=$((i + 1))
    out=$(fm_backend_hc_doc_rpc "$session" \
      '{"jsonrpc":"2.0","id":1,"method":"doc.get","params":{"name":"herdr-app"}}') \
      || { sleep "$nap"; continue; }
    value=$(printf '%s' "$out" | jq -c '.result.value // empty' 2>/dev/null) || value=
    version=$(printf '%s' "$out" | jq -r '.result.version // empty' 2>/dev/null) || version=
    case "$version" in ''|*[!0-9]*) sleep "$nap"; continue ;; esac
    present=$(printf '%s' "$value" | jq -e --arg t "$tab" 'any(.spaces[]?.tabs[]?; .id == $t)' 2>/dev/null) || present=
    if [ -z "$present" ]; then
      sleep "$nap"
      continue
    fi
    current=$(printf '%s' "$value" | jq -r --arg t "$tab" 'first(.spaces[]?.tabs[]? | select(.id == $t) | .name) // ""' 2>/dev/null)
    [ "$current" = "$name" ] && return 0
    newvalue=$(printf '%s' "$value" | jq -c --arg t "$tab" --arg n "$name" \
      '(.spaces // []) as $s | .spaces = ($s | map(.tabs = ((.tabs // []) | map(if .id == $t then .name = $n else . end))))' 2>/dev/null) || newvalue=
    [ -n "$newvalue" ] || { sleep "$nap"; continue; }
    out=$(fm_backend_hc_doc_rpc "$session" \
      "$(printf '{"jsonrpc":"2.0","id":1,"method":"doc.set","params":{"name":"herdr-app","value":%s,"version":%s}}' "$newvalue" "$version")") \
      || { sleep "$nap"; continue; }
    [ -z "$(printf '%s' "$out" | jq -r '.result.version // empty' 2>/dev/null)" ] || return 0
    kind=$(printf '%s' "$out" | jq -r '.error.data.kind // empty' 2>/dev/null)
    [ "$kind" != conflict ] || sleep "$nap"
  done
  return 1
}

# fm_backend_hc_rename_tab: name <window-label>'s tab "FM <task>" in the
# Herdr app. Projection lands a second or two after the terminal starts, so
# the retries are bounded (FM_HC_TAB_RENAME_TRIES, default 5, and
# FM_HC_TAB_RENAME_SLEEP seconds, default 0.5). The local `herdr-app do
# tab.rename` call is tried first; a missing app, a refused connection, or a
# failed rename falls back to the core document, which is the only path a
# remote app projection can show. When every path fails, one notice is
# printed and the spawn never fails: the tab name is presentation only.
fm_backend_hc_rename_tab() {  # <session> <window-label> <tab-id>
  local session=$1 label=$2 tab=$3 name tries=${FM_HC_TAB_RENAME_TRIES:-5} nap=${FM_HC_TAB_RENAME_SLEEP:-0.5} out ok i=0
  case "$label" in fm-*) name=${label#fm-} ;; *) name=$label ;; esac
  name="FM $name"
  case "$tries" in ''|*[!0-9]*) tries=5 ;; esac
  case "$nap" in ''|*[!0-9.]*) nap=0.5 ;; esac
  if command -v herdr-app >/dev/null 2>&1; then
    while [ "$i" -lt "$tries" ]; do
      i=$((i + 1))
      sleep "$nap"
      out=$(herdr-app 'do' tab.rename --id "$tab" --name "$name" 2>/dev/null) || continue
      ok=$(printf '%s' "$out" | jq -r 'if has("ok") then (.ok|tostring) else "true" end' 2>/dev/null) || ok=
      [ "$ok" != false ] && return 0
    done
  fi
  fm_backend_hc_rename_tab_doc "$session" "$tab" "$name" && return 0
  printf 'notice: could not rename tab %s to "%s" through herdr-app or its core; it keeps its default name\n' "$tab" "$name" >&2
  return 0
}

# fm_backend_hc_create_task: start a login shell terminal in <cwd> for
# <window-label>, refusing a live duplicate in this home. Prints the address.
# <project-dir> only chooses the Herdr.app space.
# --no-parent and --outlive-parent keep the terminal independent of whichever
# hc terminal firstmate itself runs in; --no-notify keeps hc from typing notes
# into any parent. fm-spawn types bash into the terminal, so on a Windows host
# the program is the host's /usr/bin/bash (Git Bash under Git for Windows) as a
# login shell; elsewhere hc's default shell runs. FM_HC_KEEP_TASKS=1 passes
# --keep so a lost terminal program is replaced with a shell at the same address.
fm_backend_hc_create_task() {  # <session> <window-label> <cwd> <project-dir>
  local session=$1 label=$2 cwd=$3 project=$4 home scoped space own dup out address bash_path
  local -a program=() keep=()
  if [ "${FM_HC_KEEP_TASKS:-}" = 1 ]; then
    keep=(--keep)
  fi
  if fm_backend_hc_windows_host; then
    bash_path=$(cygpath -w /usr/bin/bash 2>/dev/null) || bash_path=""
    [ -n "$bash_path" ] || {
      echo "error: cannot resolve Git Bash for $label: 'cygpath -w /usr/bin/bash' gave no path" >&2
      return 1
    }
    program=("$bash_path" -l)
  fi
  home=$(fm_backend_hometag)
  scoped=$(fm_backend_hc_scoped_label "$label")
  own=$(fm_backend_hc_own_space "$session") || own=
  space=$(fm_backend_hc_space "$project" "$own") || return 1
  dup=$(fm_backend_hc_cli "$session" ls --json --label "firstmate.task=$label" --label "firstmate.home=$home" 2>/dev/null) \
    || { echo "error: 'hc ls' failed for session '$session'; cannot create $label" >&2; return 1; }
  if [ -n "$(printf '%s' "$dup" | jq -r '.terminals[]?.address' 2>/dev/null)" ]; then
    echo "error: hc terminal for $label already exists in session '$session'" >&2
    return 1
  fi
  out=$(fm_backend_hc_cli "$session" run --bg --json --no-parent --outlive-parent --no-notify \
    ${keep[@]+"${keep[@]}"} \
    --cwd "$cwd" \
    --label "firstmate.task=$label" --label "firstmate.home=$home" \
    --label "herdr.space=$space" --label "herdr.tab=$scoped" \
    ${program[@]+"${program[@]}"} 2>&1) \
    || { echo "error: hc run failed for $label: $out" >&2; return 1; }
  address=$(printf '%s' "$out" | jq -r '.address // empty' 2>/dev/null)
  fm_backend_hc_address_valid "$address" || { echo "error: hc run did not return a terminal address for $label (got: $out)" >&2; return 1; }
  [ -z "$own" ] || fm_backend_hc_rename_tab "$session" "$label" "$scoped"
  printf '%s\n' "$address"
}

# fm_backend_hc_capture: the screen plus <lines> of history, the same window
# tmux's `capture-pane -S -<lines>` returns.
fm_backend_hc_capture() {  # <target> <lines> [expected-label]
  local lines=${2:-200}
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  case "$lines" in ''|*[!0-9]*) lines=200 ;; esac
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" read --lines "$lines" "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_visible_capture: the screen only (`--lines 0`).
fm_backend_hc_visible_capture() {  # <target> [expected-label]
  fm_backend_hc_target_ready "$1" "${2:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" read --lines 0 "$FM_BACKEND_HC_ADDRESS" 2>/dev/null
}

# fm_backend_hc_normalize_key: firstmate's key vocabulary onto hc key names.
fm_backend_hc_normalize_key() {  # <key>
  case "$1" in
    Enter|enter|C-m) printf 'enter' ;;
    Escape|escape|Esc|esc) printf 'esc' ;;
    C-c|c-c|ctrl+c|Ctrl+c|Ctrl+C|ctrl-c) printf 'ctrl+c' ;;
    C-u|c-u|ctrl+u|Ctrl+u|Ctrl+U|ctrl-u) printf 'ctrl+u' ;;
    Up) printf 'up' ;;
    Down) printf 'down' ;;
    Tab) printf 'tab' ;;
    *) printf '%s' "$1" ;;
  esac
}

fm_backend_hc_send_key() {  # <target> <key> [expected-label]
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" keys --json "$FM_BACKEND_HC_ADDRESS" \
    -- "$(fm_backend_hc_normalize_key "$2")" >/dev/null 2>&1
}

# fm_backend_hc_send_text_line: paste one line and submit it (`hc send`). The
# `--` delimiter keeps flag-looking text from being parsed as options.
fm_backend_hc_send_text_line() {  # <target> <text> [expected-label]
  fm_backend_hc_target_ready "$1" "${3:-}" || return 1
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" send --json "$FM_BACKEND_HC_ADDRESS" -- "$2" >/dev/null 2>&1
}

fm_backend_hc_current_path() {  # <target> [expected-label]
  local json
  fm_backend_hc_target_ready "$1" "${2:-}" || return 0
  json=$(fm_backend_hc_get "$1") || return 0
  printf '%s' "$json" | jq -r '.foreground.cwd // .cwd // empty' 2>/dev/null
}

fm_backend_hc_composer_caps() {
  printf 'styled=0\ncursor=0\nidentity=0\nrows=%s\n' "$FM_COMPOSER_CAPTURE_LINES"
}

fm_backend_hc_composer_state() {  # <target> [expected-label] -> empty|pending|pending-unproven|unknown
  local cap verdict
  cap=$(fm_backend_hc_visible_capture "$1" "${2:-}") || { printf 'unknown'; return 0; }
  verdict=$(fm_composer_classify_screen "$(fm_backend_hc_composer_caps)" "$cap")
  [ "$verdict" != need-identity ] || verdict=unknown
  printf '%s' "$verdict"
}

# fm_backend_hc_firstmate_question: whether a fresh `hc get` reports a block
# Firstmate itself published as a needs-decision mark. bin/fm-osc7501.sh
# writes that root record as app=firstmate-<harness> with kind=question, so
# the mark is positive evidence only: another app, another kind, or an
# unreadable record is not one.
fm_backend_hc_firstmate_question() {  # <target>
  local json
  json=$(fm_backend_hc_get "$1") || return 1
  printf '%s' "$json" | jq -e '
    ((.status.app // "") | startswith("firstmate")) and (.status.kind // "") == "question"' \
    >/dev/null 2>&1
}

# fm_backend_hc_send_text_submit: one `hc send --wait`, which pastes, presses
# Enter, and reports the turn it started. Echoes
# empty|pending|pending-unproven|unknown|send-failed, a subset of the
# proof-carrying submit vocabulary.
#
# A started turn or a still-working wait confirms the submit natively, which
# no composer text can fake. A program that never reports status answers
# started:null once the bounded wait times out; the send still typed and
# entered, so the verdict falls back to the composer screen, and only a
# proven pending composer gets Enter retries through the shared loop. A
# blocked terminal refuses with exit 9 before typing - unknown, with a
# diagnostic and no retries. The one block that is forced is Firstmate's own
# needs-decision mark (app firstmate-*, kind question): answering that mark
# is what it asks for, so the send retries once with --force and the same
# started/wait and composer proof decides. Every other block - another app,
# or a permission, auth, or error kind, including a real dialog - stays
# unknown and unforced. The other structured refusals (3 not_found, 11
# finished) and any other failure are send-failed.
fm_backend_hc_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [expected-label]
  local target=$1 text=$2 retries=$3 sleep_s=$4 settle=$5 expected=${6:-}
  local wait_secs out rc started wait_status verdict forced=
  case "$retries" in ''|*[!0-9]*) retries=1 ;; esac
  case "$sleep_s" in ''|*[!0-9.]*) sleep_s=0.4 ;; esac
  case "$settle" in ''|*[!0-9.]*) settle=0 ;; esac
  fm_backend_hc_target_ready "$target" "$expected" || { printf 'send-failed'; return 0; }
  wait_secs=$(awk -v r="$retries" -v s="$sleep_s" 'BEGIN { v = r * s; if (v < 1) v = 1; printf "%d", (v == int(v) ? v : int(v) + 1) }' 2>/dev/null)
  case "$wait_secs" in ''|*[!0-9]*|0) wait_secs=1 ;; esac
  out=$(fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" send --json "$FM_BACKEND_HC_ADDRESS" \
    --wait --timeout "$wait_secs" -- "$text" 2>&1)
  rc=$?
  if [ "$rc" -eq 9 ] && fm_backend_hc_firstmate_question "$target"; then
    forced=1
    out=$(fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" send --json "$FM_BACKEND_HC_ADDRESS" \
      --force --wait --timeout "$wait_secs" -- "$text" 2>&1)
    rc=$?
  fi
  case "$rc" in
    0) ;;
    9)
      if [ -n "$forced" ]; then
        echo "error: hc send refused $target - the terminal is still blocked after a forced answer to Firstmate's question mark: $out" >&2
      else
        echo "error: hc send refused $target - the terminal is blocked waiting on input (never forced): $out" >&2
      fi
      printf 'unknown'
      return 0
      ;;
    *) printf 'send-failed'; return 0 ;;
  esac
  started=$(printf '%s' "$out" | jq -r '.started // empty' 2>/dev/null)
  wait_status=$(printf '%s' "$out" | jq -r '.wait.status // empty' 2>/dev/null)
  if [ "$started" = true ] || [ "$wait_status" = working ]; then
    printf 'empty'
    return 0
  fi
  [ "$settle" = 0 ] || sleep "$settle"
  verdict=$(fm_backend_hc_composer_state "$target" "$expected")
  case "$verdict" in
    pending|pending-unproven)
      fm_composer_submit_retry_core fm_backend_hc_send_key fm_backend_hc_composer_state \
        "$target" "$retries" "$sleep_s" "$expected"
      ;;
    *) printf '%s' "$verdict" ;;
  esac
}

# fm_backend_hc_busy_state: hc's native agent status. `working` is busy; the
# settled words are idle; a terminal with no reported status is unknown.
fm_backend_hc_busy_state() {  # <target>
  local json
  json=$(fm_backend_hc_get "$1") || { printf 'unknown'; return 0; }
  case "$(printf '%s' "$json" | jq -r '.status.state // empty' 2>/dev/null)" in
    working) printf 'busy' ;;
    idle|done) printf 'idle' ;;
    *) printf 'unknown' ;;
  esac
}

# fm_backend_hc_kill: end the program and remove the terminal, then prove it is
# gone. Already absent is a silent success; a terminal still present, a core
# that cannot be read, or a terminal without this home's labels is a refusal.
fm_backend_hc_kill() {  # <target> [unused] [expected-label]
  local target=$1 expected=${3:-'*'} state
  fm_backend_hc_parse_target "$target" || return 1
  state=$(fm_backend_hc_endpoint_state "$target" "$expected")
  case "$state" in
    absent) return 0 ;;
    foreign) echo "error: hc terminal $target does not carry this task's labels; refusing to close it" >&2; return 1 ;;
    unreadable) echo "error: hc terminal $target could not be read, so it was not closed" >&2; return 1 ;;
  esac
  [ "$state" != ready ] || fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" kill --json "$FM_BACKEND_HC_ADDRESS" >/dev/null 2>&1 || true
  fm_backend_hc_cli "$FM_BACKEND_HC_SESSION" rm --json "$FM_BACKEND_HC_ADDRESS" >/dev/null 2>&1 || true
  state=$(fm_backend_hc_endpoint_state "$target")
  case "$state" in
    absent) return 0 ;;
    unreadable) echo "error: hc terminal $target could not be read after its close, so whether it survived is unknown" >&2 ;;
    *) echo "error: hc terminal $target is still present after its close" >&2 ;;
  esac
  return 1
}

# fm_backend_hc_agent_state: recovery-grade state (vocabulary owned by
# bin/fm-backend.sh's fm_backend_agent_state). A structured not_found or a
# finished terminal is `missing`. A kept terminal can have a fresh shell at
# the same address, so classify a live terminal from its foreground process.
fm_backend_hc_agent_state() {  # <target>
  local json rc fields state name argv0 args pid class group_rc
  fm_backend_hc_parse_target "${1:-}" || { printf 'unreadable'; return 0; }
  json=$(fm_backend_hc_get "$1")
  rc=$?
  if [ "$rc" -eq 3 ]; then printf 'missing'; return 0; fi
  [ "$rc" -eq 0 ] || { printf 'unreadable'; return 0; }
  fields=$(printf '%s' "$json" | jq -r '[.state // "", .foreground.name // "", .foreground.argv[0] // "",
    ((.foreground.argv // []) | join(" ")), (.foreground.pid // "" | tostring)] | @tsv' 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  IFS=$'\t' read -r state name argv0 args pid <<EOF
$fields
EOF
  case "$state" in
    finished) printf 'missing'; return 0 ;;
    live) ;;
    *) printf 'unreadable'; return 0 ;;
  esac
  [ -n "$name$argv0" ] || { printf 'unreadable'; return 0; }
  class=$(fm_agent_process_classify "$name" "$argv0" "$args" "$pid")
  [ "$class" != agent ] || { printf 'alive'; return 0; }
  # A launcher (a wrapper script, or a tool that runs the harness as a child)
  # is what hc names as the foreground; the harness itself is another member
  # of the same foreground process group, which is what tmux reads too. A shell
  # wrapper waiting on the harness is such a launcher, so a shell is only dead
  # once its group holds no harness.
  group_rc=0
  fm_backend_hc_group_has_agent "$pid" || group_rc=$?
  case "$group_rc" in
    0) printf 'alive'; return 0 ;;
    1) [ "$class" != shell ] || { printf 'dead'; return 0; } ;;
  esac
  printf 'ambiguous'
}

# fm_backend_hc_group_has_agent: whether any other process in <pid>'s process
# group classifies as a harness. Returns 0 on positive evidence, 1 when the
# group is readable and holds none, and 2 when the group cannot be read.
fm_backend_hc_group_has_agent() {  # <pid>
  local pid=$1 pgid member mpgid comm args ps_out
  case "$pid" in ''|*[!0123456789]*) return 2 ;; esac
  pgid=$(LC_ALL=C ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ') || return 2
  [ -n "$pgid" ] || return 2
  ps_out=$(LC_ALL=C ps -A -o pid=,pgid=,comm= 2>/dev/null) || return 2
  while read -r member mpgid comm; do
    [ "$mpgid" = "$pgid" ] && [ "$member" != "$pid" ] || continue
    args=$(LC_ALL=C ps -o args= -p "$member" 2>/dev/null) || return 2
    [ "$(fm_agent_process_classify "$comm" "${args%% *}" "$args" "$member")" = agent ] && return 0
  done <<EOF
$ps_out
EOF
  return 1
}

# fm_backend_hc_endpoint_absence_recheck: the control plane's absence proof
# (bin/fm-control-lib.sh's fm_control_endpoint_absence_verdict owns the
# argument). Every read is scoped to the recorded terminal's own session and
# address, so an unreachable core cannot be mistaken for a removed terminal.
# A structured not_found (exit 3) or a finished terminal proves it gone; a
# live terminal is classified from its foreground process and group; an
# unreachable core or unparseable response stays unproven.
fm_backend_hc_endpoint_absence_recheck() {  # <target>
  local target=${1:-}
  fm_backend_hc_parse_target "$target" || { printf 'unproven'; return 0; }
  case "$(fm_backend_hc_agent_state "$target")" in
    missing) printf 'gone' ;;
    alive) printf 'alive' ;;
    dead) printf 'dead' ;;
    *) printf 'unproven' ;;
  esac
}
