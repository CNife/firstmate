#!/usr/bin/env bash
# tests/fm-backend-hc.test.sh - fake-hc-CLI unit tests for the herdr-core
# session-provider adapter (bin/backends/hc.sh) and its dispatcher arms in
# bin/fm-backend.sh. tests/fm-backend-hc-smoke.test.sh drives a real isolated
# hc core; this suite pins selection, identity, keys, liveness, and close
# behavior with a stub so it runs everywhere.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-backend-hc-tests)

# The stub answers `get` from <dir>/<address>.json (exit from <address>.exit,
# 3 = not_found when no file exists), `ls` from <dir>/ls.json, `run` with
# <dir>/run.json, and removes <address>.json on `rm` unless <dir>/rm-sticks
# exists. Every call is logged with its HC_SESSION and HC_SOCKET.
make_hc_fakebin() {  # <dir> -> echoes fakebin dir
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/hc" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{
  printf 'HC_SESSION=%s HC_SOCKET=%s' "${HC_SESSION:-}" "${HC_SOCKET:-}"
  for a in "$@"; do printf '\x1f%s' "$a"; done
  printf '\n'
} >> "$D/log"
cmd=${1:-}
last=""
for a in "$@"; do last=$a; done
force=0 seen=0
for a in "$@"; do
  [ "$seen" = 1 ] && continue
  if [ "$a" = "--" ]; then seen=1; continue; fi
  [ "$a" = "--force" ] && force=1
done
case "$cmd" in
  --version) printf 'hc %s\n' "${FAKE_HC_VERSION:-0.1.14}" ;;
  server) printf '{"live":0}\n' ;;
  connect)
    while IFS= read -r req; do
      [ -n "$req" ] || continue
      id=$(printf '%s' "$req" | jq -r '.id // 1' 2>/dev/null)
      method=$(printf '%s' "$req" | jq -r '.method // empty' 2>/dev/null)
      printf '%s\n' "$method" >> "$D/doclog"
      case "$method" in
        hello)
          printf '{"jsonrpc":"2.0","id":%s,"result":{"generation":%s}}\n' "$id" "${FAKE_HC_GENERATION:-1}"
          ;;
        doc.get)
          n=$(cat "$D/doc.gets" 2>/dev/null || echo 0)
          n=$((n + 1))
          printf '%s\n' "$n" > "$D/doc.gets"
          if [ -n "${FAKE_DOC_ADOPT_AFTER:-}" ] && [ "$n" -ge "$FAKE_DOC_ADOPT_AFTER" ] \
            && [ -f "$D/doc.pending.json" ]; then
            mv "$D/doc.pending.json" "$D/doc.json"
            cur=$(cat "$D/doc.version" 2>/dev/null || echo 0)
            printf '%s\n' "$((cur + 1))" > "$D/doc.version"
          fi
          if [ -f "$D/doc.json" ]; then
            printf '{"jsonrpc":"2.0","id":%s,"result":{"value":%s,"version":%s}}\n' \
              "$id" "$(cat "$D/doc.json")" "$(cat "$D/doc.version" 2>/dev/null || echo 0)"
          else
            printf '{"jsonrpc":"2.0","id":%s,"result":{"value":null,"version":0}}\n' "$id"
          fi
          ;;
        doc.set)
          if [ -f "$D/doc.set-conflict-once" ]; then
            rm -f "$D/doc.set-conflict-once"
            cur=$(cat "$D/doc.version" 2>/dev/null || echo 0)
            printf '%s\n' "$((cur + 1))" > "$D/doc.version"
            printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"conflict","data":{"kind":"conflict"}}}\n' "$id"
            continue
          fi
          ver=$(printf '%s' "$req" | jq -r '.params.version // 0' 2>/dev/null)
          cur=$(cat "$D/doc.version" 2>/dev/null || echo 0)
          if [ "$ver" != "$cur" ]; then
            printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32000,"message":"conflict","data":{"kind":"conflict"}}}\n' "$id"
            continue
          fi
          printf '%s' "$req" | jq -c '.params.value' > "$D/doc.json"
          printf '%s\n' "$((cur + 1))" > "$D/doc.version"
          printf '{"jsonrpc":"2.0","id":%s,"result":{"version":%s}}\n' "$id" "$((cur + 1))"
          ;;
        *) printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id" ;;
      esac
    done
    ;;
  ls) cat "$D/ls.json" 2>/dev/null || printf '{"terminals":[]}\n' ;;
  run) cat "$D/run.json" ;;
  get)
    [ -f "$D/$last.exit" ] && exit "$(cat "$D/$last.exit")"
    [ -f "$D/$last.json" ] || { printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3; }
    cat "$D/$last.json"
    ;;
  rm) [ -e "$D/rm-sticks" ] || rm -f "$D/$last.json"; printf '{}\n' ;;
  read) printf 'screen of %s\n' "$last" ;;
  send)
    if [ "$force" = 1 ] && [ -f "$D/send.force-ok" ]; then
      cat "$D/send.json" 2>/dev/null || printf '{"started":true,"wait":{"status":"working"}}\n'
      exit 0
    fi
    if [ -f "$D/send.exit" ]; then
      printf '{"error":{"kind":"%s"}}\n' "$(cat "$D/send.kind" 2>/dev/null || echo blocked)" >&2
      exit "$(cat "$D/send.exit")"
    fi
    cat "$D/send.json" 2>/dev/null || printf '{"started":true,"wait":{"status":"working"}}\n'
    ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fb/hc"
  cat > "$fb/herdr-app" <<'SH'
#!/usr/bin/env bash
set -u
D="${FAKE_HC_DIR:?}"
{ for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$D/applog"
if [ -f "$D/app.fail" ]; then printf '{"ok":false}\n'; exit 1; fi
printf '{"ok":true}\n'
SH
  chmod +x "$fb/herdr-app"
  printf '%s\n' "$fb"
}

# Each case runs in its own shell with a fresh stub directory and home.
setup_case() {  # <name> -> sets D, FB, HOMEDIR
  D="$TMP_ROOT/$1"
  mkdir -p "$D"
  FB=$(make_hc_fakebin "$D")
  HOMEDIR="$D/home"
  mkdir -p "$HOMEDIR"
}

# hc_shell <script>: run <script> in bash with the adapter sourced against the
# stub. FM_HC_BIN pins the stub so an inherited FM_HC_BIN or an installed
# herdr-core never wins; CASE_HC_BIN overrides it for binary-resolution cases,
# and CASE_PATH_PREFIX puts stub tools such as a platform `uname` first on PATH.
# HOMETAG is exported so the script can build matching labels.
hc_shell() {  # <script>
  local path
  if [ -n "${CASE_HIDE_APP:-}" ]; then
    path="${CASE_PATH_PREFIX:+$CASE_PATH_PREFIX:}/usr/bin:/bin"
  else
    path="${CASE_PATH_PREFIX:+$CASE_PATH_PREFIX:}$FB:$PATH"
  fi
  FAKE_HC_DIR=$D PATH="$path" FM_HC_BIN=${CASE_HC_BIN:-$FB/hc} \
    FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    HC_SESSION=fmtest FM_HC_KEEP_TASKS=${CASE_HC_KEEP_TASKS:-0} \
    HC_TERMINAL_ID=${CASE_HC_TERMINAL_ID:-} \
    FM_HC_TAB_RENAME_SLEEP=${CASE_TAB_SLEEP:-0} FM_HC_TAB_RENAME_TRIES=${CASE_TAB_TRIES:-5} \
    FAKE_DOC_ADOPT_AFTER=${CASE_DOC_ADOPT_AFTER:-} \
    bash -c '
      . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
      fm_backend_source hc || { echo "source failed" >&2; exit 90; }
      HOMETAG=$(fm_backend_hometag)
      '"$1"
}

# terminal_json <address> <state> <task-label> <home> <fg-name> <fg-argv0>
write_terminal() {
  jq -n --arg a "$2" --arg s "$3" --arg t "$4" --arg h "$5" --arg n "$6" --arg v "$7" '
    {address: $a, state: $s, labels: {"firstmate.task": $t, "firstmate.home": $h},
     cwd: "/start", foreground: (if $n == "" then null else {name: $n, argv: [$v], cwd: "/live", pid: 1} end)}' \
    > "$1/$2.json"
}

# terminal_status <dir> <address> <app> <kind>: attach an OSC 7501 status
# record, as a program or Firstmate's own bridge would report it.
terminal_status() {
  jq --arg app "$3" --arg kind "$4" '
    .status = ({state: "blocked"}
      + (if $app == "" then {} else {app: $app} end)
      + (if $kind == "" then {} else {kind: $kind} end))' "$1/$2.json" > "$1/$2.json.tmp" \
    && mv "$1/$2.json.tmp" "$1/$2.json"
}

hometag_of() {
  FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_source hc; fm_backend_hometag'
}

# write_doc <dir> <tab-id> <name>: a core `herdr-app` document holding one
# space and one tab, at version 1. A remote app's adoption is simulated by
# doc.pending.json, which the stub moves into doc.json after a configured
# number of doc.get calls.
write_doc() {  # <dir> <tab-id> <name>
  jq -n --arg t "$2" --arg n "$3" \
    '{spaces: [{id: "sp1", name: "", tabs: [{id: $t, name: $n, root: {id: $t, type: "row", children: []}}]}]}' \
    > "$1/doc.json"
  printf '1\n' > "$1/doc.version"
}

write_doc_without_tab() {  # <dir>
  printf '%s\n' '{"spaces":[{"id":"sp1","name":"","tabs":[]}]}' > "$1/doc.json"
  printf '1\n' > "$1/doc.version"
}

write_pending_tab() {  # <dir> <tab-id> <name>
  jq -n --arg t "$2" --arg n "$3" \
    '{spaces: [{id: "sp1", name: "", tabs: [{id: $t, name: $n, root: {id: $t, type: "row", children: []}}]}]}' \
    > "$1/doc.pending.json"
}

doc_tab_name() {  # <dir> <tab-id>
  jq -r --arg t "$2" 'first(.spaces[]?.tabs[]? | select(.id == $t) | .name) // ""' "$1/doc.json" 2>/dev/null
}

# expect_refused <cmd...>: the command must exit nonzero.
expect_refused() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "expected a refusal from: ${*: -1}"
}

FM_TEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

test_hc_is_spawn_capable_and_needs_app_signals() {
  local out
  # HC_TERMINAL_ID alone is never a selection: it reaches every process an hc
  # terminal starts. This env lacks the app-terminal claim defined in
  # docs/hc-backend.md "Runtime auto-detection"; an open window is irrelevant.
  out=$(bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_validate_spawn hc && echo spawn-ok
    unset TMUX HERDR_ENV CMUX_WORKSPACE_ID TERM_PROGRAM REX_BLOCK __CFBundleIdentifier HC_TERMINAL_SOCKET
    HC_TERMINAL_ID=t7 HC_SESSION=x HERDR_APP_HOME="'"$TMP_ROOT"'/no-app-home" fm_backend_detect >/dev/null && echo detected || echo not-detected
    fm_backend_required_tools hc' 2>&1)
  assert_contains "$out" spawn-ok "hc must be spawn-capable"
  assert_contains "$out" not-detected "bare HC_TERMINAL_* markers without an app signal must not select hc"
  assert_contains "$out" "hc jq treehouse" "hc needs hc, jq and treehouse"
  pass "hc: spawn-capable, detects only on the Herdr app signals, with its tool set"
}

test_create_task_is_independent_labeled_and_refuses_duplicates() {
  local out tag
  setup_case create
  printf '{"address":"t9"}\n' > "$D/run.json"
  out=$(hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj')
  assert_equals "$out" t9 "create_task prints the new address"
  tag=$(hometag_of)
  out=$(grep $'\x1frun\x1f' "$D/log")
  assert_not_contains "$out" --keep "default task terminals must not be kept"
  for want in HC_SESSION=fmtest --no-parent --outlive-parent --no-notify $'--cwd\x1f/proj' \
    "firstmate.task=fm-a1" "firstmate.home=$tag" "herdr.space=fm-$tag" "herdr.tab=$tag-fm-a1"; do
    assert_contains "$out" "$want" "hc run must carry $want"
  done
  printf '{"terminals":[{"address":"t9"}]}\n' > "$D/ls.json"
  : > "$D/log"
  expect_refused hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj'
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "a live duplicate must not start a second terminal"
  pass "hc: create_task starts an independent labeled terminal and refuses a duplicate"
}

test_create_task_keeps_terminal_only_when_requested() {
  setup_case keep
  printf '{"address":"t9"}\n' > "$D/run.json"
  CASE_HC_KEEP_TASKS=1 hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /worktree /proj' \
    >/dev/null || fail "opted-in create_task must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" $'\x1f--keep\x1f' "an opted-in terminal must pass --keep to hc run"
  pass "hc: create_task passes --keep on opt-in"
}

# expected_hash <sha256-prefix> <cksum-crc-hex>: the suffix this host yields,
# the leading SHA-256 hex where shasum or sha256sum exists, else the POSIX
# cksum CRC in hex. Both constants are precomputed from the exact name.
expected_hash() {
  if command -v shasum >/dev/null 2>&1 || command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1"
  else
    printf '%s' "$2"
  fi
}

# config/hc-spaces picks the Herdr.app space: absent keeps one space per
# home, `project` gives one per home and project directory (expected hashes
# come from expected_hash on the exact directory name), FM_HC_SPACE pins
# one id over both, comments are ignored, and an unknown or doubled value
# refuses before hc run.
test_create_task_space_follows_hc_spaces() {
  local tag out demo
  setup_case spaces
  printf '{"address":"t9"}\n' > "$D/run.json"
  tag=$(hometag_of)
  demo="fm-$tag-demo-$(expected_hash 2a97516c cbe1a486)"
  mkdir -p "$HOMEDIR/config"
  printf 'project\n' > "$HOMEDIR/config/hc-spaces"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt/1/demo "/x/projects/My Proj"' >/dev/null \
    || fail "a project-space create_task must succeed"
  out=$(grep $'\x1frun\x1f' "$D/log")
  assert_contains "$out" "herdr.space=fm-$tag-My-Proj-$(expected_hash 87f66ddd ac82c9c1)"$'\x1f' "project mode must name the space after the sanitized project directory plus a hash of its exact name"
  assert_contains "$out" $'--cwd\x1f/wt/1/demo' "the project argument must not change the terminal cwd"
  : > "$D/log"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt/2 /x/projects/My-Proj' >/dev/null || fail "a second project-space create_task must succeed"
  out=$(grep $'\x1frun\x1f' "$D/log")
  assert_contains "$out" "herdr.space=fm-$tag-My-Proj-$(expected_hash e0b656d0 024a9a99)"$'\x1f' "names that sanitize alike must get different spaces"
  : > "$D/log"
  printf 'home\n' > "$HOMEDIR/config/hc-spaces"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo' >/dev/null || fail "home mode must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=fm-$tag"$'\x1f' "home mode keeps the one home space"
  : > "$D/log"
  printf 'project\n' > "$HOMEDIR/config/hc-spaces"
  FM_HC_SPACE=pinned hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo' >/dev/null || fail "a pinned space must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=pinned"$'\x1f' "FM_HC_SPACE must win over config/hc-spaces"
  : > "$D/log"
  printf '# group by project\n\n  project  # one space each\n' > "$HOMEDIR/config/hc-spaces"
  hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo' >/dev/null || fail "a commented value must succeed"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=$demo"$'\x1f' "comments, blank lines, and surrounding whitespace must be ignored"
  : > "$D/log"
  printf 'per-project\n' > "$HOMEDIR/config/hc-spaces"
  expect_refused hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo'
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "an unknown config/hc-spaces value must not start a terminal"
  printf 'home\nproject\n' > "$HOMEDIR/config/hc-spaces"
  expect_refused hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo'
  assert_not_contains "$(cat "$D/log")" $'\x1frun\x1f' "two config/hc-spaces values must not start a terminal"
  pass "hc: config/hc-spaces selects one space per home or per project, FM_HC_SPACE pins it, and a bad value refuses"
}

# An explicit project config wins over Firstmate's own terminal space; only
# absent, empty, or home defers to the own-terminal space.
test_project_space_wins_over_firstmates_own_space() {
  local out tag
  setup_case project-own
  printf '{"address":"t9"}\n' > "$D/run.json"
  printf '{"labels":{"herdr.space":"spfirstmate"}}\n' > "$D/t75.json"
  mkdir -p "$HOMEDIR/config"
  printf 'project\n' > "$HOMEDIR/config/hc-spaces"
  tag=$(hometag_of)
  out=$(CASE_HC_TERMINAL_ID=t75 hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /wt /x/projects/demo')
  assert_equals "$out" t9 "project-space create_task still prints the new address"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=fm-$tag-demo-$(expected_hash 2a97516c cbe1a486)" \
    "an explicit project config must win over firstmate's own terminal space"
  pass "hc: config/hc-spaces project wins over firstmate's own terminal space"
}

# make_platform_fakebin <dir>: a `uname` that reports FAKE_UNAME (or fails
# when FAKE_UNAME_FAIL is set) and a `cygpath` that logs its arguments and,
# per FAKE_CYGPATH (ok|fail|empty), prints a Windows bash path, fails, or
# prints nothing. Prepended to PATH, it stands in for the host platform.
make_platform_fakebin() {  # <dir> -> echoes fakebin dir
  local pb="$1/platformbin"
  mkdir -p "$pb"
  cat > "$pb/uname" <<'SH'
#!/usr/bin/env bash
[ -z "${FAKE_UNAME_FAIL:-}" ] || exit 1
printf '%s\n' "${FAKE_UNAME:?}"
SH
  cat > "$pb/cygpath" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_HC_DIR:?}/cygpath.log"
case "${FAKE_CYGPATH:-ok}" in
  ok) printf '%s\n' 'C:\Git\usr\bin\bash.exe' ;;
  empty) : ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$pb/uname" "$pb/cygpath"
  printf '%s\n' "$pb"
}

# expected_run_line <hometag> [program...]: the exact logged `hc run` call for
# task fm-a1 in /proj, with any program appended after the labels.
expected_run_line() {  # <hometag> [program...]
  local tag=$1 a
  shift
  printf 'HC_SESSION=fmtest HC_SOCKET='
  for a in run --bg --json --no-parent --outlive-parent --no-notify --cwd /proj \
    --label firstmate.task=fm-a1 --label "firstmate.home=$tag" \
    --label "herdr.space=fm-$tag" --label "herdr.tab=$tag-fm-a1" "$@"; do
    printf '\x1f%s' "$a"
  done
  printf '\n'
}

# Workers must start in the shell fm-spawn types into: on a native-Windows bash
# (uname MINGW*, MSYS*, CYGWIN*) hc run gets Git Bash as a login shell, while
# every other platform keeps hc's default shell with unchanged arguments.
test_create_task_shell_follows_the_host_platform() {
  local tag pb os want out
  setup_case platform
  printf '{"address":"t9"}\n' > "$D/run.json"
  pb=$(make_platform_fakebin "$D")
  tag=$(hometag_of)
  for os in MINGW64_NT-10.0-26100 MINGW32_NT-10.0 MSYS_NT-10.0-26100 CYGWIN_NT-10.0-26100 \
    Linux Darwin FreeBSD; do
    : > "$D/log"
    rm -f "$D/cygpath.log"
    case "$os" in
      MINGW*|MSYS*|CYGWIN*) want=$(expected_run_line "$tag" 'C:\Git\usr\bin\bash.exe' -l) ;;
      *) want=$(expected_run_line "$tag") ;;
    esac
    out=$(FAKE_UNAME=$os CASE_PATH_PREFIX=$pb hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj')
    assert_equals t9 "$out" "create_task on $os prints the new address"
    assert_equals "$want" "$(grep $'\x1frun\x1f' "$D/log")" "hc run arguments on $os"
    case "$os" in
      MINGW*|MSYS*|CYGWIN*)
        assert_equals "-w /usr/bin/bash" "$(cat "$D/cygpath.log")" "$os resolves Git Bash as a Windows path" ;;
      *) [ ! -e "$D/cygpath.log" ] || fail "$os must not consult cygpath" ;;
    esac
  done
  : > "$D/log"
  out=$(FAKE_UNAME_FAIL=1 CASE_PATH_PREFIX=$pb hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj')
  assert_equals t9 "$out" "create_task without a readable platform prints the new address"
  assert_equals "$(expected_run_line "$tag")" "$(grep $'\x1frun\x1f' "$D/log")" \
    "an unreadable platform keeps hc's default shell"
  pass "hc: create_task starts Git Bash on native-Windows bash and the default shell elsewhere"
}

# A Windows host whose Git Bash path cannot be resolved must refuse before any
# hc call instead of starting hc's default shell or an empty program.
test_create_task_refuses_an_unresolved_git_bash() {
  local pb mode err rc
  setup_case nobash
  printf '{"address":"t9"}\n' > "$D/run.json"
  pb=$(make_platform_fakebin "$D")
  for mode in fail empty; do
    : > "$D/log"
    rc=0
    err=$(FAKE_UNAME=MINGW64_NT-10.0 FAKE_CYGPATH=$mode CASE_PATH_PREFIX=$pb \
      hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj /proj' 2>&1 >/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || fail "an unresolved Git Bash ($mode) must refuse"
    assert_contains "$err" "Git Bash" "the refusal ($mode) names Git Bash"
    assert_equals "" "$(cat "$D/log")" "an unresolved Git Bash ($mode) must not reach hc"
  done
  pass "hc: create_task refuses when Git Bash cannot be resolved on Windows"
}
test_create_task_prefers_firstmates_own_space() {
  local out tag
  setup_case space
  printf '{"address":"t9"}\n' > "$D/run.json"
  printf '{"labels":{"herdr.space":"spfirstmate"}}\n' > "$D/t75.json"
  out=$(CASE_HC_TERMINAL_ID=t75 hc_shell 'fm_backend_hc_create_task fmtest fm-a1 /proj')
  assert_equals "$out" t9 "create_task still prints the new address"
  tag=$(hometag_of)
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=spfirstmate" \
    "a readable own-terminal space must be carried on the new terminal"
  : > "$D/log"
  rm -f "$D/t75.json"
  out=$(CASE_HC_TERMINAL_ID=t75 hc_shell 'fm_backend_hc_create_task fmtest fm-a2 /proj')
  assert_equals "$out" t9 "an unreadable own terminal must not block the spawn"
  assert_contains "$(grep $'\x1frun\x1f' "$D/log")" "herdr.space=fm-$tag" \
    "an unreadable own-terminal record must fall back to fm-<hometag>"
  pass "hc: create_task joins firstmate's own app space and falls back when it cannot read it"
}

test_create_task_renames_the_tab_through_the_local_app() {
  local out tag
  setup_case rename
  printf '{"address":"t9"}\n' > "$D/run.json"
  printf '{"labels":{"herdr.space":"spfirstmate"}}\n' > "$D/t75.json"
  tag=$(hometag_of)
  out=$(CASE_HC_TERMINAL_ID=t75 hc_shell 'fm_backend_hc_create_task fmtest fm-hc-crewmate-space-projection /proj' 2>&1)
  assert_equals "$(printf '%s\n' "$out" | sed -n 1p)" t9 "create_task prints the address first"
  assert_contains "$(cat "$D/applog")" $'\x1fdo\x1ftab.rename\x1f--id\x1f'"$tag-fm-hc-crewmate-space-projection" \
    "rename must name the tab id the terminal was labeled with"
  assert_contains "$(cat "$D/applog")" $'\x1f--name\x1fFM hc-crewmate-space-projection' \
    "rename must prefix the task name with 'FM '"
  assert_not_contains "$(cat "$D/doclog" 2>/dev/null)" doc. \
    "the local fast path must not touch the core document"
  pass "hc: the local herdr-app fast path names the projected tab without a core document write"
}

test_create_task_falls_back_to_the_core_document() {
  local out tag tab
  setup_case rename-fallback
  printf '{"address":"t9"}\n' > "$D/run.json"
  printf '{"labels":{"herdr.space":"spfirstmate"}}\n' > "$D/t75.json"
  tag=$(hometag_of)
  tab=$tag-fm-a3
  write_doc "$D" "$tab" ""
  : > "$D/app.fail"
  out=$(CASE_TAB_TRIES=2 CASE_HC_TERMINAL_ID=t75 hc_shell 'fm_backend_hc_create_task fmtest fm-a3 /proj' 2>&1)
  assert_equals "$(printf '%s\n' "$out" | sed -n 1p)" t9 "a failed local rename must never fail the spawn"
  assert_equals "$(wc -l < "$D/applog" | tr -d ' ')" 2 "local retries are bounded by the configured tries"
  assert_equals "FM a3" "$(doc_tab_name "$D" "$tab")" \
    "a failing local app must name the tab through the core document"
  assert_not_contains "$out" notice: "a successful document write prints no notice"
  pass "hc: a failed local tab rename falls back to the core document"
}

test_rename_tab_reports_a_missing_herdr_app() {
  local out
  setup_case noapp
  out=$(CASE_HIDE_APP=1 CASE_TAB_TRIES=2 hc_shell 'fm_backend_hc_rename_tab fmtest fm-a1 tabid; echo "rc=$?"' 2>&1)
  assert_contains "$out" "notice: could not rename tab tabid to \"FM a1\" through herdr-app or its core" \
    "a tab that never appears prints one notice naming both paths"
  assert_contains "$out" $'\nrc=0' "a missing app and core tab must not fail the caller"
  assert_equals "$(printf '%s\n' "$out" | grep -c 'notice:')" 1 "only one notice is printed"
  assert_equals "$(grep -c '^doc.get$' "$D/doclog")" 2 "the adoption wait is bounded by the configured tries"
  assert_equals "$(grep -c '^doc.set$' "$D/doclog")" 0 "a tab that never appears is never written"
  pass "hc: rename_tab degrades to one notice when no herdr-app path succeeds"
}

test_rename_tab_waits_for_remote_adoption() {
  local out
  setup_case adopt
  write_doc_without_tab "$D"
  write_pending_tab "$D" tabid ""
  out=$(CASE_HIDE_APP=1 CASE_DOC_ADOPT_AFTER=2 hc_shell 'fm_backend_hc_rename_tab fmtest fm-a1 tabid; echo "rc=$?"' 2>&1)
  assert_equals "$(printf '%s\n' "$out" | tail -1)" rc=0 "a delayed adoption must not fail the caller"
  assert_not_contains "$out" notice: "a successful adoption wait prints no notice"
  assert_equals "FM a1" "$(doc_tab_name "$D" tabid)" "the tab name must land in the core document"
  assert_equals "$(grep -c '^doc.get$' "$D/doclog")" 2 "the wait must re-read until the tab is adopted"
  assert_equals "$(grep -c '^doc.set$' "$D/doclog")" 1 "one version-matched write names the adopted tab"
  assert_equals "$(cat "$D/doc.version")" 3 "the adoption and the write each advance the document version"
  pass "hc: rename_tab waits for a remote app to adopt the tab, then writes its name"
}

test_rename_tab_retries_a_conflicting_document_write() {
  local out
  setup_case conflict
  write_doc "$D" tabid ""
  : > "$D/doc.set-conflict-once"
  out=$(CASE_HIDE_APP=1 hc_shell 'fm_backend_hc_rename_tab fmtest fm-a1 tabid; echo "rc=$?"' 2>&1)
  assert_equals "$(printf '%s\n' "$out" | tail -1)" rc=0 "a version conflict must not fail the caller"
  assert_not_contains "$out" notice: "a retried conflict prints no notice"
  assert_equals "FM a1" "$(doc_tab_name "$D" tabid)" "the retried write must name the tab"
  assert_equals "$(grep -c '^doc.set$' "$D/doclog")" 2 "a conflict must re-read and write again"
  assert_equals "$(cat "$D/doc.version")" 3 "the refused write and the accepted write each advance the version"
  pass "hc: rename_tab re-reads and retries a conflicted document write"
}

test_control_interrupt_delivers_the_harness_keys() {
  local tag out rc=0 id=hcint1
  setup_case interrupt
  tag=$(hometag_of)
  write_terminal "$D" t2 live "fm-$id" "$tag" 2.1.312 claude
  mkdir -p "$HOMEDIR/state" "$HOMEDIR/data"
  printf 'window=fmtest:t2\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nharness=claude\nkind=scout\nbackend=hc\nhc_session=fmtest\nhc_terminal=t2\n' \
    "$id" "$D" "$D" > "$HOMEDIR/state/$id.meta"
  out=$(FAKE_HC_DIR=$D PATH="$FB:$PATH" FM_HC_BIN="$FB/hc" FM_HOME=$HOMEDIR FM_ROOT_OVERRIDE=$HOMEDIR \
    FM_STATE_OVERRIDE="$HOMEDIR/state" FM_DATA_OVERRIDE="$HOMEDIR/data" FM_CONTROL_POLL=0.05 \
    "$FM_TEST_ROOT/bin/fm-control.sh" "$id" interrupt 2>&1) || rc=$?
  expect_code 0 "$rc" "interrupt on an hc task should succeed"$'\n'"$out"
  assert_contains "$(grep $'\x1fkeys\x1f' "$D/log")" $'keys\x1f--json\x1ft2\x1f--\x1fesc' "interrupt must press Escape on the recorded terminal"
  pass "hc: fm-control interrupt delivers the harness's interrupt key"
}

test_foreign_or_unlabeled_terminal_gets_no_input_and_no_close() {
  local tag
  setup_case foreign
  tag=$(hometag_of)
  write_terminal "$D" t3 live fm-other "$tag" zsh /bin/zsh
  write_terminal "$D" t4 live fm-a1 other-home zsh /bin/zsh
  write_terminal "$D" t5 live "" "" zsh /bin/zsh
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:t3 Enter fm-a1'
  expect_refused hc_shell 'fm_backend_send_key hc fmtest:t4 Enter fm-a1'
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t5'
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t4'
  assert_not_contains "$(cat "$D/log")" $'\x1fkeys\x1f' "no key may reach a foreign terminal"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "no foreign terminal may be closed"
  pass "hc: another task's, another home's, or an unlabeled terminal gets no input and no close"
}

test_invalid_session_never_reaches_hc() {
  setup_case session
  expect_refused hc_shell 'fm_backend_hc_cli "" ls'
  expect_refused hc_shell 'fm_backend_send_key hc :t2 Enter'
  assert_equals "$(cat "$D/log" 2>/dev/null)" "" "an empty or malformed session must not call hc"
  pass "hc: an empty session never falls through to the ambient core"
}

# hc 0.1.14 lets an exported HC_SOCKET win over HC_SESSION, so an inherited one
# would send every call to another core.
test_inherited_socket_never_overrides_the_session() {
  setup_case socket
  HC_SOCKET=/elsewhere/other.sock hc_shell 'fm_backend_hc_cli fmtest ls' >/dev/null
  assert_contains "$(cat "$D/log")" "HC_SESSION=fmtest HC_SOCKET="$'\x1f'"ls" "hc must run with HC_SOCKET unset"
  pass "hc: an inherited HC_SOCKET never overrides the session pin"
}

test_agent_state_classifies_foreground_and_absence() {
  local tag out
  setup_case state
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" 2.1.312 claude
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  write_terminal "$D" t3 finished fm-a1 "$tag" "" ""
  write_terminal "$D" t4 live fm-a1 "$tag" node node
  write_terminal "$D" t5 live fm-a1 "$tag" "" ""
  printf '1\n' > "$D/t6.exit"
  write_terminal "$D" t8 live fm-a1 "$tag" zsh /bin/zsh
  jq 'del(.foreground.pid)' "$D/t8.json" > "$D/t8.tmp" && mv "$D/t8.tmp" "$D/t8.json"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell 'for a in t1 t2 t3 t4 t5 t6 t7 t8; do printf "%s=%s " $a "$(fm_backend_agent_state hc fmtest:$a)"; done')
  assert_equals "$out" "t1=alive t2=dead t3=missing t4=ambiguous t5=unreadable t6=unreadable t7=missing t8=ambiguous " \
    "agent_state over claude, shell, finished, other, no foreground, core error, not found, and an unreadable foreground process group"
  pass "hc: agent_state maps foreground, finished, not_found and core errors onto the shared vocabulary"
}

test_agent_state_reads_a_shell_wrappers_group() {
  local tag out wrapper
  setup_case wrapper
  tag=$(hometag_of)
  # A shell wrapper in its own process group, waiting on a harness child.
  set -m
  bash -c '(exec -a claude sleep 30); :' &
  wrapper=$!
  set +m
  write_terminal "$D" t9 live fm-a1 "$tag" bash bash
  jq --argjson p "$wrapper" '.foreground.pid = $p' "$D/t9.json" > "$D/t9.tmp" && mv "$D/t9.tmp" "$D/t9.json"
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -g "$wrapper" -f '^claude' >/dev/null && break; sleep 0.1; done
  out=$(hc_shell 'fm_backend_agent_state hc fmtest:t9')
  kill -- "-$wrapper" 2>/dev/null || true
  wait "$wrapper" 2>/dev/null || true
  assert_equals "$out" alive "a shell wrapper running a harness child is alive"
  pass "hc: agent_state reads a shell wrapper's process group before calling it dead"
}

test_kill_proves_the_terminal_is_gone() {
  local tag
  setup_case kill
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  hc_shell 'fm_backend_kill hc fmtest:t1' || fail "closing a live own terminal must succeed"
  assert_contains "$(cat "$D/log")" $'\x1fkill\x1f--json\x1ft1' "kill must end the program"
  assert_contains "$(cat "$D/log")" $'\x1frm\x1f--json\x1ft1' "kill must remove the terminal"
  hc_shell 'fm_backend_kill hc fmtest:t1' || fail "an already-gone terminal is a silent success"
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  touch "$D/rm-sticks"
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t2'
  pass "hc: kill ends and removes the terminal and refuses when it survives"
}

test_kill_refuses_another_tasks_terminal() {
  local tag
  setup_case kill-label
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-other "$tag" zsh /bin/zsh
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  expect_refused hc_shell 'fm_backend_kill hc fmtest:t1 "" fm-a1'
  [ -f "$D/t1.json" ] || fail "another task's terminal must stay alive"
  assert_not_contains "$(cat "$D/log")" $'\x1fkill\x1f' "another task's terminal must not be closed"
  hc_shell 'fm_backend_kill hc fmtest:t2 "" fm-a1' || fail "closing the task's own labeled terminal must succeed"
  [ ! -f "$D/t2.json" ] || fail "the task's own terminal must be removed"
  pass "hc: teardown's expected label refuses another task's terminal and closes the matching one"
}

test_capture_and_current_path_read_the_recorded_terminal() {
  local tag out
  setup_case read
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  out=$(hc_shell 'fm_backend_capture hc fmtest:t1 40 fm-a1; fm_backend_visible_capture hc fmtest:t1 fm-a1; fm_backend_hc_current_path fmtest:t1 fm-a1')
  assert_contains "$out" "screen of t1" "capture reads the recorded terminal"
  assert_contains "$out" "/live" "current_path prefers the foreground cwd"
  assert_contains "$(cat "$D/log")" $'read\x1f--lines\x1f40\x1ft1' "capture asks for the requested history"
  assert_contains "$(cat "$D/log")" $'read\x1f--lines\x1f0\x1ft1' "visible capture reads the screen only"
  pass "hc: capture, visible capture, and current path read the recorded terminal"
}

test_endpoint_absence_recheck_proves_gone_and_live_classes() {
  local tag out
  setup_case absence
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" claude claude
  write_terminal "$D" t2 live fm-a1 "$tag" zsh /bin/zsh
  write_terminal "$D" t3 finished fm-a1 "$tag" "" ""
  # t4 has no record at all, so the fake answers exit 3 (not_found).
  printf 'broken\n' > "$D/t5.json"
  printf '2\n' > "$D/t6.exit"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell '. "'"$FM_TEST_ROOT"'/bin/fm-control-lib.sh"
for a in t1 t2 t3 t4 t5 t6; do
printf "%s=%s " "$a" "$(fm_backend_hc_endpoint_absence_recheck fmtest:$a)"
done')
  assert_equals "$out" "t1=alive t2=dead t3=gone t4=gone t5=unproven t6=unproven " \
    "absence recheck must prove gone from not_found/finished, classify live, and leave errors unproven"
  out=$(hc_shell '. "'"$FM_TEST_ROOT"'/bin/fm-control-lib.sh"
fm_control_endpoint_absence_verdict hc fmtest:t1
fm_control_endpoint_absence_verdict hc fmtest:t4')
  assert_contains "$out" $'alive\t' "the control verdict must report a live terminal as alive"
  assert_contains "$out" $'gone\t' "the control verdict must report a missing terminal as gone"
  : > "$D/log"
  hc_shell 'HC_SESSION=ambient fm_backend_hc_endpoint_absence_recheck fmtest:t1' >/dev/null
  assert_contains "$(cat "$D/log")" 'HC_SESSION=fmtest ' "absence recheck must address the recorded session, never the ambient one"
  pass "hc: endpoint absence recheck proves gone only from not_found/finished and binds the recorded session"
}

test_hc_busy_classification_trusts_only_working_native() {
  local tag out state
  setup_case busy
  tag=$(hometag_of)
  state="$D/state"
  mkdir -p "$state"
  write_terminal "$D" t1 live fm-a1 "$tag" claude claude
  jq '.status = {state: "working"}' "$D/t1.json" > "$D/t1.tmp" && mv "$D/t1.tmp" "$D/t1.json"
  # shellcheck disable=SC2016 # the inner shell expands it
  out=$(hc_shell '. "'"$FM_TEST_ROOT"'/bin/fm-busy-lib.sh"
fm_busy_classify hc fmtest:t1 claude a1 "'"$state"'"')
  assert_equals "$out" "busy hc-native" "hc status.state=working must classify busy hc-native"
  jq '.status = {state: "idle"}' "$D/t1.json" > "$D/t1.tmp" && mv "$D/t1.tmp" "$D/t1.json"
  out=$(hc_shell '. "'"$FM_TEST_ROOT"'/bin/fm-busy-lib.sh"
fm_busy_classify hc fmtest:t1 agy a1 "'"$state"'"')
  assert_equals "$out" "unknown agy-regex" "native idle must fall through, never classify idle"
  pass "hc: busy classification trusts only hc status.state=working as hc-native"
}

test_endpoint_validation_binds_hc_meta() {
  local meta out
  setup_case meta
  meta="$D/a1.meta"
  printf 'window=fmtest:t4\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=t4\n' > "$meta"
  out=$(bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 && echo "$FM_BACKEND_VALIDATED_BACKEND $FM_BACKEND_VALIDATED_TARGET"')
  assert_equals "$out" "hc fmtest:t4" "a consistent hc record validates to its target"
  printf 'window=fmtest:t5\nendpoint_task_id=a1\nworktree=/wt\nproject=/p\nbackend=hc\nhc_session=fmtest\nhc_terminal=t4\n' > "$meta"
  expect_refused bash -c '. "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "'"$meta"'" a1 2>/dev/null'
  pass "hc: endpoint validation requires window to equal hc_session:hc_terminal"
}

test_container_ensure_gates_binary_version_and_generation() {
  local out
  setup_case gate
  out=$(hc_shell 'fm_backend_hc_container_ensure')
  assert_equals "$out" fmtest "container_ensure prints the session after every gate passes"
  : > "$D/log"
  FAKE_HC_VERSION=0.1.9 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_VERSION=bogus expect_refused hc_shell 'fm_backend_hc_container_ensure'
  CASE_HC_KEEP_TASKS=1 FAKE_HC_VERSION=0.1.14 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  CASE_HC_KEEP_TASKS=1 FAKE_HC_VERSION=0.1.15 hc_shell 'fm_backend_hc_container_ensure' >/dev/null \
    || fail "hc 0.1.15 must accept kept tasks"
  FAKE_HC_GENERATION=2 expect_refused hc_shell 'fm_backend_hc_container_ensure'
  FAKE_HC_GENERATION=1 hc_shell 'fm_backend_hc_container_ensure' >/dev/null \
    || fail "generation 1 must be accepted"
  assert_contains "$(cat "$D/log")" $'\x1fconnect\x1f' "container_ensure must run the hello handshake"
  pass "hc: container_ensure refuses a misnamed, old, or wrong-generation binary"
}

test_send_text_submit_confirms_through_send_wait() {
  local tag out log
  setup_case submit
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" empty "a started turn confirms the submit"
  log=$(grep $'\x1fsend\x1f' "$D/log")
  assert_contains "$log" $'--wait\x1f--timeout\x1f' "submit must confirm through send --wait"
  assert_contains "$log" $'\x1f--\x1fdeploy now' "the text must arrive after the -- delimiter"
  printf '9\n' > "$D/send.exit"
  printf 'blocked\n' > "$D/send.kind"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1' 2>&1)
  assert_contains "$out" unknown "a blocked terminal is unknown, never forced"
  assert_contains "$out" blocked "the refusal must name the blocked cause"
  printf '11\n' > "$D/send.exit"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" send-failed "a finished terminal is send-failed"
  printf '3\n' > "$D/send.exit"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" send-failed "a missing terminal is send-failed"
  rm -f "$D/send.exit" "$D/send.kind"
  printf '{"started":null,"wait":{"status":"idle","timed_out":true}}\n' > "$D/send.json"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "deploy now" 3 0.4 0 fm-a1')
  assert_equals "$out" unknown "a silent program falls back to the composer screen, which cannot prove empty on a plain pane"
  pass "hc: send_text_submit proves the turn through send --wait and never forces a blocked terminal"
}

# A worker parked on its own needs-decision mark reports blocked kind=question
# with app=firstmate-<harness> (bin/fm-osc7501.sh), and hc refuses to type into
# a blocked terminal. Answering that mark is what it asks for, so the submit
# forces exactly one retry; every other block stays refused as before.
test_send_forces_only_firstmates_own_question_mark() {
  local tag out
  setup_case force
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  printf '9\n' > "$D/send.exit"
  printf 'blocked\n' > "$D/send.kind"
  terminal_status "$D" t1 firstmate-omp question
  : > "$D/send.force-ok"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "answer: red" 3 0.4 0 fm-a1')
  assert_equals "$out" empty "a firstmate question mark takes one forced answer, then proves the send"
  assert_equals "$(grep -c $'\x1fsend\x1f' "$D/log")" 2 "the marked answer retries exactly once"
  assert_contains "$(cat "$D/log")" $'send\x1f--json\x1ft1\x1f--force\x1f--wait' \
    "the retry must force the answer"
  assert_contains "$(cat "$D/log")" $'\x1f--\x1fanswer: red' "the retry must carry the same text"

  setup_case force-foreign
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  printf '9\n' > "$D/send.exit"
  printf 'blocked\n' > "$D/send.kind"
  terminal_status "$D" t1 omp question
  : > "$D/send.force-ok"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "answer: red" 3 0.4 0 fm-a1' 2>&1)
  assert_contains "$out" unknown "another app's question stays unknown"
  assert_contains "$out" blocked "the refusal must name the blocked cause"
  assert_equals "$(grep -c $'\x1fsend\x1f' "$D/log")" 1 "another app's question is never forced"

  setup_case force-permission
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  printf '9\n' > "$D/send.exit"
  printf 'blocked\n' > "$D/send.kind"
  terminal_status "$D" t1 firstmate-omp permission
  : > "$D/send.force-ok"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "answer: red" 3 0.4 0 fm-a1' 2>&1)
  assert_contains "$out" unknown "a firstmate permission block stays unknown"
  assert_equals "$(grep -c $'\x1fsend\x1f' "$D/log")" 1 "only kind=question is forced"

  setup_case force-unmarked
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  printf '9\n' > "$D/send.exit"
  printf 'blocked\n' > "$D/send.kind"
  : > "$D/send.force-ok"
  out=$(hc_shell 'fm_backend_hc_send_text_submit fmtest:t1 "answer: red" 3 0.4 0 fm-a1' 2>&1)
  assert_contains "$out" unknown "a terminal with no status record stays unknown"
  assert_equals "$(grep -c $'\x1fsend\x1f' "$D/log")" 1 "no status record is never forced"
  pass "hc: only Firstmate's own needs-decision mark is forced, and only once"
}

test_send_delimiters_and_binary_socket_pins() {
  local tag out
  setup_case pins
  tag=$(hometag_of)
  write_terminal "$D" t1 live fm-a1 "$tag" zsh /bin/zsh
  hc_shell 'fm_backend_hc_send_text_line fmtest:t1 "-rf / --force" fm-a1' \
    || fail "send_text_line must accept flag-looking text"
  assert_contains "$(cat "$D/log")" $'send\x1f--json\x1ft1\x1f--\x1f-rf / --force' \
    "flag-looking text must arrive after the -- delimiter"
  out=$(FM_HC_SOCKET=/tmp/pinned.sock hc_shell 'fm_backend_hc_cli fmtest ls'; cat "$D/log")
  assert_contains "$out" "HC_SOCKET=/tmp/pinned.sock" "FM_HC_SOCKET must pin the socket for the call"
  CASE_HC_BIN=/nonexistent/hc expect_refused hc_shell 'fm_backend_hc_cli fmtest ls'
  mkdir -p "$D/pinned"
  cp "$FB/hc" "$D/pinned/hc"
  out=$(CASE_HC_BIN="$D/pinned/hc" hc_shell 'fm_backend_hc_bin')
  assert_equals "$out" "$D/pinned/hc" "FM_HC_BIN must win over an hc on PATH"
  pass "hc: send text is -- delimited, and FM_HC_BIN/FM_HC_SOCKET pin the call"
}

test_required_tool_check_uses_the_adapter_resolver() {
  local out
  setup_case tools
  mkdir -p "$D/core-only" "$D/none"
  cp "$FB/hc" "$D/core-only/herdr-core"
  out=$(env -u FM_HC_BIN PATH="$D/core-only:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo core-only-ok' 2>&1)
  assert_contains "$out" core-only-ok "a herdr-core-only install must satisfy the hc tool check"
  out=$(FM_HC_BIN="$FB/hc" PATH="$D/none:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo pinned-ok' 2>&1)
  assert_contains "$out" pinned-ok "an FM_HC_BIN-only install must satisfy the hc tool check"
  out=$(FM_HC_BIN=/nonexistent/hc PATH="$FB:/usr/bin:/bin" "$BASH" -c '
    . "'"$FM_TEST_ROOT"'/bin/fm-backend.sh"
    fm_backend_required_tool_available hc hc && echo found || echo missing' 2>&1)
  assert_contains "$out" missing "an unusable FM_HC_BIN must report hc missing even with hc on PATH"
  pass "hc: the bootstrap tool check resolves hc exactly as the adapter does"
}

fm_test_run \
  test_hc_is_spawn_capable_and_needs_app_signals \
  test_required_tool_check_uses_the_adapter_resolver \
  test_create_task_is_independent_labeled_and_refuses_duplicates \
  test_create_task_keeps_terminal_only_when_requested \
  test_create_task_space_follows_hc_spaces \
  test_project_space_wins_over_firstmates_own_space \
  test_create_task_shell_follows_the_host_platform \
  test_create_task_refuses_an_unresolved_git_bash \
  test_create_task_prefers_firstmates_own_space \
  test_create_task_renames_the_tab_through_the_local_app \
  test_create_task_falls_back_to_the_core_document \
  test_rename_tab_reports_a_missing_herdr_app \
  test_rename_tab_waits_for_remote_adoption \
  test_rename_tab_retries_a_conflicting_document_write \
  test_control_interrupt_delivers_the_harness_keys \
  test_foreign_or_unlabeled_terminal_gets_no_input_and_no_close \
  test_invalid_session_never_reaches_hc \
  test_inherited_socket_never_overrides_the_session \
  test_agent_state_classifies_foreground_and_absence \
  test_agent_state_reads_a_shell_wrappers_group \
  test_kill_proves_the_terminal_is_gone \
  test_kill_refuses_another_tasks_terminal \
  test_capture_and_current_path_read_the_recorded_terminal \
  test_endpoint_absence_recheck_proves_gone_and_live_classes \
  test_hc_busy_classification_trusts_only_working_native \
  test_endpoint_validation_binds_hc_meta \
  test_container_ensure_gates_binary_version_and_generation \
  test_send_text_submit_confirms_through_send_wait \
  test_send_forces_only_firstmates_own_question_mark \
  test_send_delimiters_and_binary_socket_pins
