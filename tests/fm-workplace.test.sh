#!/usr/bin/env bash
# shellcheck disable=SC2016 # single-quoted snippets expand their positional parameters in the child shell
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-workplace)
LIB="$ROOT/bin/fm-workplace-lib.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
MERGE_LOCAL="$ROOT/bin/fm-merge-local.sh"

make_fake_ovnfs() {
  local fakebin=$1
  cat > "$fakebin/ovnfs" <<'SH'
#!/usr/bin/env bash
set -eu
state=${FAKE_OVNFS_STATE:?}
root=${FAKE_OVNFS_ROOT:?}
mkdir -p "$state" "$root"
db="$state/checkouts.json"
calls="$state/calls.log"
[ -f "$db" ] || printf '{"checkouts":[],"snapshots":[]}\n' > "$db"
counter="$state/counter"
[ -f "$counter" ] || printf '0\n' > "$counter"
printf '%s\n' "$*" >> "$calls"
case "${1:-}" in
  ls)
    [ -z "${FAKE_OVNFS_FAIL_LS:-}" ] || exit 1
    cat "$db"
    ;;
  new)
    shift
    name= rev= dir=
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name=$2; shift 2 ;;
        --rev) rev=$2; shift 2 ;;
        --*) echo "unknown option $1" >&2; exit 2 ;;
        *) dir=$1; shift ;;
      esac
    done
    [ -n "$name" ] && [ -n "$rev" ] && [ -n "$dir" ] || exit 2
    if [ -n "${FAKE_OVNFS_EPERM_ATTEMPTS:-}" ]; then
      attempts_file="$state/eperm-attempts"
      n=$(cat "$attempts_file" 2>/dev/null || echo 0)
      n=$((n + 1))
      printf '%s\n' "$n" > "$attempts_file"
      if [ "$n" -le "$FAKE_OVNFS_EPERM_ATTEMPTS" ]; then
        if [ "${FAKE_OVNFS_EPERM_STDERR:-1}" = 1 ]; then
          printf 'fusermount3: mount failed: Operation not permitted\n' >&2
        else
          printf 'ovnfs daemon transient error\n' >&2
        fi
        [ -z "${FAKE_OVNFS_SERVE_LOG:-}" ] || printf '%s\n' 'fusermount3: mount failed: Operation not permitted' >> "$FAKE_OVNFS_SERVE_LOG"
        exit 1
      fi
    fi
    [ -z "${FAKE_OVNFS_FAIL_NEW:-}" ] || { echo "ovnfs daemon unavailable" >&2; exit 1; }
    [ ! -e "$root/$name" ] || { echo "checkout exists" >&2; exit 1; }
    git clone -q --no-hardlinks "$dir" "$root/$name"
    git -C "$root/$name" checkout -q --detach "$rev"
    src=$(cd "$dir" && pwd -P)
    path=$(cd "$root/$name" && pwd -P)
    n=$(cat "$counter")
    n=$((n + 1))
    printf '%s\n' "$n" > "$counter"
    id="INST-${name}-${n}"
    if [ -n "${FAKE_OVNFS_OMIT_ID:-}" ]; then
      jq --arg n "$name" --arg p "$path" --arg s "$src" \
        '.checkouts += [{name:$n,id:"",path:$p,source:$s}]' "$db" > "$db.tmp"
    else
      jq --arg id "$id" --arg n "$name" --arg p "$path" --arg s "$src" \
        '.checkouts += [{name:$n,id:$id,path:$p,source:$s}]' "$db" > "$db.tmp"
    fi
    mv "$db.tmp" "$db"
    printf '%s\n' "$path"
    ;;
  rm)
    shift
    name=${1:-}
    shift || true
    ifid= force=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --if-id) ifid=$2; shift 2 ;;
        --force) force=1; shift ;;
        *) shift ;;
      esac
    done
    [ -z "${FAKE_OVNFS_FAIL_RM:-}" ] || { echo "ovnfs rm failed" >&2; exit 1; }
    row=$(jq -r --arg n "$name" --arg id "$ifid" \
      '.checkouts[] | select(.name == $n and (.id == $id or $id == "")) | .id + "\t" + .path + "\t" + .source' "$db" | head -n 1)
    [ -n "$row" ] || { echo "rm refused: name or instance id mismatch" >&2; exit 1; }
    found=${row%%$'\t'*}
    rest=${row#*$'\t'}
    path=${rest%%$'\t'*}
    source=${rest#*$'\t'}
    if [ "$force" != 1 ] && [ -n "${FAKE_OVNFS_PROTECT_UNLANDED:-}" ]; then
      if [ -n "$(git -C "$path" status --porcelain --untracked-files=all 2>/dev/null)" ]; then
        echo "rm refused: dirty checkout" >&2
        exit 1
      fi
      head=$(git -C "$path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)
      if [ -n "$head" ] && ! git -C "$source" branch -a --contains "$head" 2>/dev/null | grep -q .; then
        echo "rm refused: checkout holds a commit no branch of $source reaches" >&2
        exit 1
      fi
    fi
    rm -rf -- "$path"
    jq --arg n "$name" --arg id "$found" \
      '.checkouts |= map(select((.name == $n and .id == $id) | not))' "$db" > "$db.tmp"
    mv "$db.tmp" "$db"
    ;;
  *)
    exit 2
    ;;
esac
SH
  chmod +x "$fakebin/ovnfs"
}

make_fake_hc_spawn_stub() {
  local fakebin=$1
  cat > "$fakebin/hc" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  --version) printf 'hc %s\n' "${FAKE_HC_VERSION:-0.1.15}" ;;
  server) printf '{}\n' ;;
  connect)
    cat >/dev/null
    printf '{"jsonrpc":"2.0","id":1,"result":{"generation":1}}\n'
    ;;
  ls) printf '{"terminals":[]}\n' ;;
  run)
    [ -z "${FAKE_HC_FAIL_RUN:-}" ] || { printf 'hc run failed\n' >&2; exit 1; }
    cwd=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --cwd) cwd=${2:-}; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\n' "$cwd" >> "${FAKE_HC_RUN_LOG:?}"
    printf '{"address":"t1"}\n'
    ;;
  send) exit 1 ;;
  get) printf '{"error":{"kind":"not_found"}}\n' >&2; exit 3 ;;
  *) printf '{}\n' ;;
esac
SH
  chmod +x "$fakebin/hc"
}

make_fake_treehouse() {
  local fakebin=$1
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_TREEHOUSE_CALLS:?}:$*" >> "${FAKE_TREEHOUSE_LOG:-/dev/null}"
case "${1:-}" in
  get) printf '%s\n' "${FAKE_TREEHOUSE_PATH:?}" ;;
  return) exit 0 ;;
esac
SH
  chmod +x "$fakebin/treehouse"
}

new_project() {
  local dir=$1
  fm_git_init_commit "$dir"
}

run_lib() {
  local home=$1
  shift
  env -u FM_WORKPLACE_PROVIDER FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" "$@"
}

test_provider_resolution() {
  local home out rc
  home="$TMP_ROOT/provider-home"
  mkdir -p "$home/config"
  out=$(run_lib "$home" /usr/bin/bash -c '. "$1"; fm_workplace_provider' _ "$LIB")
  [ "$out" = ovnfs ] || fail "missing config/workplace must default to ovnfs, got '$out'"
  : > "$home/config/workplace"
  out=$(run_lib "$home" /usr/bin/bash -c '. "$1"; fm_workplace_provider' _ "$LIB")
  [ "$out" = ovnfs ] || fail "empty config/workplace must default to ovnfs, got '$out'"
  printf 'treehouse\n' > "$home/config/workplace"
  out=$(run_lib "$home" /usr/bin/bash -c '. "$1"; fm_workplace_provider' _ "$LIB")
  [ "$out" = treehouse ] || fail "config/workplace=treehouse must select treehouse, got '$out'"
  printf 'ovnfs\n' > "$home/config/workplace"
  out=$(run_lib "$home" env FM_WORKPLACE_PROVIDER=treehouse /usr/bin/bash -c '. "$1"; fm_workplace_provider' _ "$LIB")
  [ "$out" = treehouse ] || fail "FM_WORKPLACE_PROVIDER must override config/workplace, got '$out'"
  printf 'bogus\n' > "$home/config/workplace"
  rc=0
  out=$(run_lib "$home" /usr/bin/bash -c '. "$1"; fm_workplace_provider' _ "$LIB" 2>&1) || rc=$?
  expect_code 1 "$rc" "invalid config/workplace must fail"
  assert_contains "$out" "unknown workplace provider" "invalid config/workplace did not explain itself"
  printf 'treehouse\n' > "$home/config/workplace"
  out=$(run_lib "$home" /usr/bin/bash -c '. "$1"; fm_workplace_provider' _ "$LIB")
  pass "workplace provider defaults to ovnfs and honors config and env overrides"
}

test_ovnfs_failures_do_not_fall_back() {
  local case_dir home fakebin now path out rc
  case_dir="$TMP_ROOT/ovnfs-fail"
  home="$case_dir/home"
  mkdir -p "$home/config" "$case_dir/fake" "$case_dir/state" "$case_dir/root"
  fakebin="$case_dir/fake"
  make_fake_ovnfs "$fakebin"
  mkdir -p "$case_dir/missing"
  make_fake_treehouse "$case_dir/missing"
  now=$(fm_test_base_path_sans "$PATH" ovnfs)
  new_project "$case_dir/project"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  export FAKE_TREEHOUSE_CALLS=mark FAKE_TREEHOUSE_LOG="$case_dir/treehouse.log"
  : > "$FAKE_TREEHOUSE_LOG"
  path="$case_dir/missing:$now"
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$path" FAKE_OVNFS_STATE="$FAKE_OVNFS_STATE" FAKE_OVNFS_ROOT="$FAKE_OVNFS_ROOT" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t-missing' _ "$LIB" "$case_dir/project" 2>&1) || rc=$?
  expect_code 1 "$rc" "missing ovnfs must fail explicitly"
  assert_contains "$out" "ovnfs" "missing ovnfs failure did not name ovnfs"
  [ ! -s "$FAKE_TREEHOUSE_LOG" ] || fail "missing ovnfs fell back to treehouse"
  path="$fakebin:$now"
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$path" FAKE_OVNFS_FAIL_NEW=1 FAKE_OVNFS_STATE="$FAKE_OVNFS_STATE" FAKE_OVNFS_ROOT="$FAKE_OVNFS_ROOT" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t-fail' _ "$LIB" "$case_dir/project" 2>&1) || rc=$?
  expect_code 1 "$rc" "ovnfs new failure must fail explicitly"
  assert_contains "$out" "ovnfs new failed" "ovnfs new failure did not explain itself"
  [ ! -s "$FAKE_TREEHOUSE_LOG" ] || fail "failed ovnfs new fell back to treehouse"
  pass "missing ovnfs and ovnfs new failures fail explicitly without falling back to treehouse"
}

test_branch_flow_and_import() {
  local case_dir home fakebin project wt id sha base out rc
  case_dir="$TMP_ROOT/branch-flow"
  home="$case_dir/home"
  mkdir -p "$home/config" "$home/state" "$case_dir/fake" "$case_dir/state" "$case_dir/root"
  fakebin="$case_dir/fake"
  make_fake_ovnfs "$fakebin"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  new_project "$case_dir/project"
  project="$case_dir/project"
  base=$(git -C "$project" rev-parse HEAD)
  fm_write_meta "$home/state/t1.meta" \
    "kind=ship" "mode=local-only" "branch=fm/t1" "worktree=$case_dir/root/t1" \
    "workplace=ovnfs" "workplace_id=INST-t1-1" "project=$project"
  wt=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t1' _ "$LIB" "$project")
  [ "$wt" = "$case_dir/root/t1" ] || fail "acquire returned '$wt'"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$base" ] || fail "checkout did not start at the resolved base commit"
  id=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_instance_id "$2" t1 "$3"' _ "$LIB" "$project" "$wt")
  [ "$id" = INST-t1-1 ] || fail "instance id lookup returned '$id'"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_prepare_branch "$2" fm/t1' _ "$LIB" "$wt"
  [ "$(git -C "$wt" symbolic-ref --short HEAD)" = fm/t1 ] || fail "prepare_branch did not check out fm/t1"
  [ -z "$(git -C "$wt" status --porcelain --untracked-files=all)" ] || fail "fresh checkout is not clean"
  printf 'change\n' > "$wt/change.txt"
  git -C "$wt" add change.txt
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid commit -qm change
  sha=$(git -C "$wt" rev-parse HEAD)
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_dod_accept_ship_done ship local-only "$2" "$3" "done [at=1797780000]: ready in branch fm/t1" "$4" t1 "$5"' \
    _ "$ROOT/bin/fm-dod-lib.sh" "$wt" "$project" "$home/state" "$home/state/t1.meta"
  [ "$(sed -n 's/^local_done_head=//p' "$home/state/t1.meta")" = "$sha" ] || fail "done gate did not record local_done_head"
  [ -z "$(git -C "$project" rev-parse --verify --quiet "refs/heads/fm/t1^{commit}" || true)" ] || fail "done gate created the project task branch before merge"
  [ "$(git -C "$project" rev-parse --verify "refs/remotes/ovnfs/t1^{commit}")" = "$sha" ] || fail "done gate did not fetch the branch into refs/remotes/ovnfs/t1"
  fm_write_meta "$home/state/t-other.meta" \
    "kind=ship" "mode=local-only" "branch=fm/t1" "worktree=$wt" "project=$project"
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_dod_accept_ship_done ship local-only "$2" "$3" "done [at=1797780000]: ready in branch fm/t1" "$4" t-other "$5"' \
    _ "$ROOT/bin/fm-dod-lib.sh" "$wt" "$project" "$home/state" "$home/state/t-other.meta" 2>&1) || rc=$?
  expect_code 1 "$rc" "another task must not use the temporary OVNFS tracking ref as delivery evidence"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_import_local_branch "$2" fm/t1 "$3"' _ "$LIB" "$project" "$sha"
  [ "$(git -C "$project" rev-parse "refs/heads/fm/t1^{commit}")" = "$sha" ] || fail "import did not create refs/heads/fm/t1"
  git -C "$project" update-ref "refs/heads/fm/t1" "$base"
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_import_local_branch "$2" fm/t1 "$3"' _ "$LIB" "$project" "$sha" 2>&1) || rc=$?
  expect_code 1 "$rc" "import must refuse an existing branch at a different commit"
  assert_contains "$out" "refusing to overwrite" "import refusal did not explain itself"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_cleanup_tracking_ref "$2" t1' _ "$LIB" "$project"
  [ -z "$(git -C "$project" rev-parse --verify --quiet "refs/remotes/ovnfs/t1" || true)" ] || fail "cleanup_tracking_ref left a tracking ref behind"
  pass "OVNFS branch creation, done fetch, compare-and-swap import, and tracking-ref cleanup work"
}

test_release_checks() {
  local case_dir home fakebin project wt id out rc state_file commit
  case_dir="$TMP_ROOT/release-checks"
  home="$case_dir/home"
  mkdir -p "$home/config" "$case_dir/fake" "$case_dir/state" "$case_dir/root"
  fakebin="$case_dir/fake"
  make_fake_ovnfs "$fakebin"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  new_project "$case_dir/project"
  project="$case_dir/project"
  wt=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t2' _ "$LIB" "$project")
  id=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_instance_id "$2" t2 "$3"' _ "$LIB" "$project" "$wt")
  printf 'dirty\n' > "$wt/dirty.txt"
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_release "$2" "$3" t2 0 "$4" ovnfs' _ "$LIB" "$project" "$wt" "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "release must refuse a dirty checkout"
  assert_contains "$out" "uncommitted changes" "dirty release refusal did not explain itself"
  rm -f "$wt/dirty.txt"
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_release "$2" "$3" t2 0 "" ovnfs' _ "$LIB" "$project" "$wt" 2>&1) || rc=$?
  expect_code 1 "$rc" "release must refuse a missing instance id"
  assert_contains "$out" "requires a recorded instance id" "missing instance id refusal did not explain itself"
  state_file="$FAKE_OVNFS_STATE/checkouts.json"
  jq '.checkouts[0].id = "REPLACED-ID"' "$state_file" > "$state_file.tmp"
  mv "$state_file.tmp" "$state_file"
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_release "$2" "$3" t2 0 "$4" ovnfs' _ "$LIB" "$project" "$wt" "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "release must refuse a replaced instance id"
  assert_contains "$out" "instance changed" "replaced instance id refusal did not explain itself"
  jq --arg id "$id" '.checkouts[0].id = $id' "$state_file" > "$state_file.tmp"
  mv "$state_file.tmp" "$state_file"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_prepare_branch "$2" fm/t2' _ "$LIB" "$wt"
  printf 'pushed\n' > "$wt/pushed.txt"
  git -C "$wt" add pushed.txt
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid commit -qm pushed
  commit=$(git -C "$wt" rev-parse HEAD)
  export FAKE_OVNFS_PROTECT_UNLANDED=1
  rc=0
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_release "$2" "$3" t2 0 "$4" ovnfs' _ "$LIB" "$project" "$wt" "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "release must let native ovnfs refuse a commit no source branch reaches"
  [ -d "$wt" ] || fail "release removed the checkout despite native commit refusal"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_prepare_release_ref "$2" "$3" t2' _ "$LIB" "$project" "$wt"
  [ "$(git -C "$project" rev-parse --verify "refs/remotes/ovnfs/t2^{commit}")" = "$commit" ] \
    || fail "release preparation did not fetch the checkout HEAD into the tracking ref"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_release "$2" "$3" t2 0 "$4" ovnfs' _ "$LIB" "$project" "$wt" "$id"
  [ ! -e "$wt" ] || fail "release did not remove the checkout"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_cleanup_tracking_ref "$2" t2' _ "$LIB" "$project"
  [ -z "$(git -C "$project" rev-parse --verify --quiet 'refs/remotes/ovnfs/t2' || true)" ] \
    || fail "release cleanup left the tracking ref behind"
  pass "OVNFS release refuses dirty work, missing ids, and replaced ids, then removes a valid checkout"
}

test_spawn_done_merge_teardown() {
  local case_dir home project fakebin id wt sha out rc meta state_file
  case_dir="$TMP_ROOT/full-flow"
  home="$case_dir/home"
  project="$case_dir/project"
  id=fullflow
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config" "$case_dir/fake" "$case_dir/state" "$case_dir/root"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  make_fake_ovnfs "$fakebin"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id"
  new_project "$project"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  out=$(fm_test_run_spawn "$home" "$case_dir/root/$id" "$fakebin" "$id" "$project" --mode local-only --yolo off 2>&1)
  rc=$?
  expect_code 0 "$rc" "OVNFS spawn should succeed"$'\n'"$out"
  meta="$home/state/$id.meta"
  assert_grep 'workplace=ovnfs' "$meta" "spawn did not record workplace=ovnfs"
  assert_grep 'workplace_id=INST-fullflow-1' "$meta" "spawn did not record the OVNFS instance id"
  wt="$case_dir/root/$id"
  [ "$(git -C "$wt" symbolic-ref --short HEAD)" = "fm/$id" ] || fail "spawn did not check out the task branch"
  printf 'worker\n' > "$wt/worker.txt"
  git -C "$wt" add worker.txt
  git -C "$wt" -c user.name=t -c user.email=t@example.invalid commit -qm worker
  sha=$(git -C "$wt" rev-parse HEAD)
  printf 'dirty\n' > "$wt/dirty.txt"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$PATH" \
    /usr/bin/bash "$TEARDOWN" "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "teardown must refuse dirty OVNFS worktree"
  assert_contains "$out" "uncommitted changes" "dirty teardown refusal did not explain itself"
  [ -d "$wt" ] || fail "dirty teardown removed the OVNFS checkout"
  rm -f "$wt/dirty.txt"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$PATH" \
    /usr/bin/bash "$TEARDOWN" "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "teardown must refuse unlanded OVNFS commits"
  assert_contains "$out" "not yet merged" "unlanded teardown refusal did not explain itself"
  [ -d "$wt" ] || fail "unlanded teardown removed the OVNFS checkout"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_dod_accept_ship_done ship local-only "$2" "$3" "done [at=1797780001]: ready in branch fm/fullflow" "$4" fullflow "$5"' \
    _ "$ROOT/bin/fm-dod-lib.sh" "$wt" "$project" "$home/state" "$meta"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" PATH="$fakebin:$PATH" \
    /usr/bin/bash "$MERGE_LOCAL" "$id"
  [ "$(git -C "$project" rev-parse refs/heads/main)" = "$sha" ] || fail "fm-merge-local did not fast-forward local main"
  [ -z "$(git -C "$project" rev-parse --verify --quiet 'refs/remotes/ovnfs/fullflow' || true)" ] || fail "merge left the OVNFS tracking ref behind"
  cp "$meta" "$case_dir/meta.bak"
  sed -i '/^workplace_id=/d' "$meta"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$PATH" \
    /usr/bin/bash "$TEARDOWN" "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "teardown must refuse a missing workplace_id"
  assert_contains "$out" "workplace_id" "missing workplace_id teardown refusal did not explain itself"
  [ -d "$wt" ] || fail "teardown with missing workplace_id removed the checkout"
  cp "$case_dir/meta.bak" "$meta"
  state_file="$FAKE_OVNFS_STATE/checkouts.json"
  jq '.checkouts[0].id = "REPLACED-ID"' "$state_file" > "$state_file.tmp"
  mv "$state_file.tmp" "$state_file"
  printf 'lock\n' > "$wt/.git/index.lock"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$PATH" \
    /usr/bin/bash "$TEARDOWN" "$id" 2>&1) || rc=$?
  expect_code 1 "$rc" "teardown must refuse a replaced instance id"
  assert_contains "$out" "refusing to release" "replaced instance id teardown refusal did not explain itself"
  [ -d "$wt" ] || fail "teardown with replaced instance id removed the checkout"
  [ -e "$wt/.git/index.lock" ] || fail "teardown modified the replaced checkout before validating its instance id"
  rm -f "$wt/.git/index.lock"
  jq '.checkouts[0].id = "INST-fullflow-1"' "$state_file" > "$state_file.tmp"
  mv "$state_file.tmp" "$state_file"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$PATH" \
    /usr/bin/bash "$TEARDOWN" "$id" 2>&1)
  rc=$?
  expect_code 0 "$rc" "teardown should succeed after landed OVNFS work"$'\n'"$out"
  [ ! -e "$wt" ] || fail "teardown did not remove the OVNFS checkout"
  [ -z "$(git -C "$project" rev-parse --verify --quiet 'refs/remotes/ovnfs/fullflow' || true)" ] || fail "teardown left the OVNFS tracking ref behind"
  pass "OVNFS spawn, writer commit, done gate, local merge, and teardown form a complete protected flow"
}

test_spawn_refuses_missing_instance_id() {
  local case_dir home project fakebin id out rc
  case_dir="$TMP_ROOT/spawn-missing-id"
  home="$case_dir/home"
  project="$case_dir/project"
  id=no-id
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config" "$case_dir/fake" "$case_dir/state" "$case_dir/root"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  make_fake_ovnfs "$fakebin"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id"
  new_project "$project"
  rc=0
  out=$(FAKE_OVNFS_OMIT_ID=1 FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root" \
    fm_test_run_spawn "$home" "$case_dir/root/$id" "$fakebin" "$id" "$project" --mode local-only --yolo off 2>&1) || rc=$?
  expect_code 1 "$rc" "spawn must fail when the OVNFS instance id is unreadable"
  assert_contains "$out" "instance id" "spawn failure did not name the missing instance id"
  [ ! -e "$home/state/$id.meta" ] || fail "spawn published meta without an OVNFS instance id"
  pass "spawn refuses to publish meta when the OVNFS instance id is unreadable"
}

test_ovnfs_brief_and_provider_for_meta() {
  local case_dir home out line
  case_dir="$TMP_ROOT/brief-meta"
  home="$case_dir/home"
  mkdir -p "$home/config" "$home/data/t-brief" "$home/state"
  printf 'codex\n' > "$home/config/crew-harness"
  out=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-brief.sh" t-brief some-proj --mode local-only 2>&1) || fail "OVNFS brief scaffold failed: $out"
  assert_grep 'disposable OVNFS checkout of' "$home/data/t-brief/brief.md" "OVNFS brief did not name its checkout provider"
  assert_grep 'it is already checked out at the task base commit' "$home/data/t-brief/brief.md" "OVNFS brief did not say the task branch is already checked out"
  assert_no_grep 'First action: create your branch' "$home/data/t-brief/brief.md" "OVNFS brief still instructed branch creation"
  fm_write_meta "$home/state/t-legacy.meta" "kind=ship" "mode=local-only" "branch=fm/t-legacy"
  line=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" /usr/bin/bash -c '. "$1"; fm_workplace_provider_for_meta "$2"' _ "$LIB" "$home/state/t-legacy.meta")
  [ "$line" = treehouse ] || fail "legacy task meta without workplace must resolve to treehouse, got '$line'"
  fm_write_meta "$home/state/t-ov.meta" "kind=ship" "workplace=ovnfs"
  line=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" /usr/bin/bash -c '. "$1"; fm_workplace_provider_for_meta "$2"' _ "$LIB" "$home/state/t-ov.meta")
  [ "$line" = ovnfs ] || fail "meta workplace=ovnfs did not resolve to ovnfs"
  pass "OVNFS brief wording and legacy meta provider resolution are correct"
}

test_originless_spawn_from_home_and_arbitrary_cwd() {
  local case_dir home project fakebin id_home id_any out rc probe
  case_dir="$TMP_ROOT/originless-spawn-cwd"
  home="$case_dir/home"
  project="$case_dir/project"
  id_home=originless-home
  id_any=originless-any
  mkdir -p "$home/data/$id_home" "$home/data/$id_any" "$home/projects" "$home/state" "$home/config" \
    "$case_dir/fake" "$case_dir/state" "$case_dir/root" "$case_dir/any-cwd"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  make_fake_ovnfs "$fakebin"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id_home"
  fm_test_spawn_brief "$home" "$id_any"
  new_project "$project"
  git -C "$home" init -q -b main
  git -C "$home" remote add origin "https://example.invalid/home.git"
  git -C "$project" config include.path ovnfs-remotes
  cat > "$project/.git/ovnfs-remotes" <<'EOF'
# Written by ovnfs: one remote per live checkout of this repository.
[remote "ovnfs/prior-task"]
	url = /nonexistent/ovnfs/git/prior-task
	fetch = +HEAD:refs/remotes/ovnfs/prior-task/HEAD
	tagOpt = --no-tags
	pruneTags = false
	followRemoteHEAD = never
EOF
  ! git -C "$project" remote get-url origin >/dev/null 2>&1 \
    || fail "fixture unexpectedly configured an origin remote"
  probe=$( cd "$home" && FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" \
    /usr/bin/bash -c '. "$1"; if fm_workplace_has_origin_config "$2"; then echo yes; else echo no; fi' _ "$LIB" "$project" )
  [ "$probe" = no ] \
    || fail "origin probe from the home cwd mistook the home repository or ovnfs remotes for project origin"
  rc=0
  out=$( cd "$home" && FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root" \
    fm_test_run_spawn "$home" "$case_dir/root/$id_home" "$fakebin" "$id_home" "$project" --mode local-only --yolo off 2>&1 ) || rc=$?
  expect_code 0 "$rc" "a no-origin local-only project must spawn from the home cwd"$'\n'"$out"
  assert_contains "$out" "spawned $id_home" "spawn from the home cwd did not report success"
  assert_grep "worktree=$case_dir/root/$id_home" "$home/state/$id_home.meta" \
    "spawn from the home cwd did not record its worktree"
  rc=0
  out=$( cd "$case_dir/any-cwd" && FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root" \
    fm_test_run_spawn "$home" "$case_dir/root/$id_any" "$fakebin" "$id_any" "$project" --mode local-only --yolo off 2>&1 ) || rc=$?
  expect_code 0 "$rc" "a no-origin local-only project must spawn from an arbitrary cwd"$'\n'"$out"
  assert_contains "$out" "spawned $id_any" "spawn from an arbitrary cwd did not report success"
  assert_grep "worktree=$case_dir/root/$id_any" "$home/state/$id_any.meta" \
    "spawn from an arbitrary cwd did not record its worktree"
  [ ! -e "$project/.git/FETCH_HEAD" ] || fail "spawn fetched origin for a project with no origin"
  pass "a no-origin local-only project with ovnfs remotes spawns from the home cwd and any cwd"
}

test_treehouse_explicit_provider() {
  local case_dir home fakebin path wt out
  case_dir="$TMP_ROOT/treehouse-provider"
  home="$case_dir/home"
  mkdir -p "$home/config" "$case_dir/fake" "$case_dir/root"
  printf 'treehouse\n' > "$home/config/workplace"
  fakebin="$case_dir/fake"
  make_fake_treehouse "$fakebin"
  new_project "$case_dir/project"
  export FAKE_TREEHOUSE_CALLS=th FAKE_TREEHOUSE_LOG="$case_dir/th.log"
  : > "$FAKE_TREEHOUSE_LOG"
  path="$fakebin:$PATH"
  wt="$case_dir/root/th-wt"
  mkdir -p "$wt"
  wt=$(FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$path" FAKE_TREEHOUSE_PATH="$wt" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" th-task' _ "$LIB" "$case_dir/project")
  [ "$wt" = "$case_dir/root/th-wt" ] || fail "treehouse acquire returned '$wt'"
  grep -q 'get --lease --lease-holder th-task' "$FAKE_TREEHOUSE_LOG" || fail "treehouse provider did not lease via treehouse get"
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$path" \
    /usr/bin/bash -c '. "$1"; fm_workplace_release "$2" "$3" th-task 0 "" treehouse' _ "$LIB" "$case_dir/project" "$wt"
  grep -q 'return --force' "$FAKE_TREEHOUSE_LOG" || fail "treehouse provider did not return via treehouse return"
  pass "explicit treehouse provider keeps the existing acquire and release path"
}

test_secondmate_home_seed_records_instance_id() {
  local case_dir root parent fakebin state rootdir home out marker marker_id db
  case_dir="$TMP_ROOT/home-seed"
  root="$case_dir/root"
  parent="$case_dir/parent"
  fakebin="$case_dir/fake"
  state="$case_dir/state"
  rootdir="$case_dir/checkouts"
  mkdir -p "$root" "$parent/data/mate-ovnfs" "$parent/state" "$parent/config" "$parent/projects" \
    "$fakebin" "$state" "$rootdir"
  cp -a "$ROOT/bin" "$root/bin"
  printf '# test\n' > "$root/AGENTS.md"
  git -C "$root" init -q -b main
  git -C "$root" add -A
  git -C "$root" -c user.name=t -c user.email=t@example.invalid commit -qm root
  make_fake_ovnfs "$fakebin"
  FM_HOME="$parent" FM_ROOT_OVERRIDE="$root" "$root/bin/fm-brief.sh" mate-ovnfs --secondmate --no-projects >/dev/null
  sed -i 's/^{TASK}$/home seed scope/' "$parent/data/mate-ovnfs/brief.md"
  out=$(env -u FM_WORKPLACE_PROVIDER FAKE_OVNFS_STATE="$state" FAKE_OVNFS_ROOT="$rootdir" FM_HOME="$parent" FM_ROOT_OVERRIDE="$root" \
    PATH="$fakebin:$PATH" "$ROOT/bin/fm-home-seed.sh" mate-ovnfs - --no-projects 2>&1) \
    || fail "OVNFS secondmate home seed failed: $out"
  home=$(printf '%s\n' "$out" | sed -n 's/^home=//p' | head -n 1)
  [ -n "$home" ] && [ -d "$home" ] || fail "seed did not report an OVNFS home: $out"
  [ "$home" = "$rootdir/mate-ovnfs" ] || fail "seed home '$home' is not the OVNFS checkout"
  marker="$home/state/.workplace-id"
  [ -f "$marker" ] || fail "seed did not write state/.workplace-id"
  assert_grep 'workplace_id=INST-mate-ovnfs-' "$marker" "seed marker did not record the OVNFS instance id"
  assert_grep '- mate-ovnfs -' "$parent/data/secondmates.md" "seed did not register the OVNFS secondmate"
  marker_id=$(FAKE_OVNFS_STATE="$state" FAKE_OVNFS_ROOT="$rootdir" FM_HOME="$parent" FM_CONFIG_OVERRIDE="$parent/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_required_id "$2" marker' _ "$LIB" "$marker")
  fm_write_meta "$parent/state/mate-ovnfs.meta" \
    "kind=secondmate" "workplace=ovnfs" "workplace_id=$marker_id"
  FAKE_OVNFS_STATE="$state" FAKE_OVNFS_ROOT="$rootdir" FM_HOME="$parent" FM_CONFIG_OVERRIDE="$parent/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_validate_home "$2" "$3" mate-ovnfs "$4" "$5"' _ "$LIB" "$root" "$home" "$marker" "$parent/state/mate-ovnfs.meta" \
    || fail "seeded secondmate home failed its recorded instance ownership check"
  db="$state/checkouts.json"
  jq '.checkouts[0].id = "REPLACED-ID"' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
  if FAKE_OVNFS_STATE="$state" FAKE_OVNFS_ROOT="$rootdir" FM_HOME="$parent" FM_CONFIG_OVERRIDE="$parent/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_validate_home "$2" "$3" mate-ovnfs "$4" "$5"' _ "$LIB" "$root" "$home" "$marker" "$parent/state/mate-ovnfs.meta" >/dev/null 2>&1; then
    fail "replaced secondmate home instance was accepted"
  fi
  jq --arg id "$marker_id" '.checkouts[0].id = $id' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
  rm -f "$marker"
  if FAKE_OVNFS_STATE="$state" FAKE_OVNFS_ROOT="$rootdir" FM_HOME="$parent" FM_CONFIG_OVERRIDE="$parent/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_validate_home "$2" "$3" mate-ovnfs "$4" "$5"' _ "$LIB" "$root" "$home" "$marker" "$parent/state/mate-ovnfs.meta" >/dev/null 2>&1; then
    fail "missing secondmate home workplace marker was accepted"
  fi
  pass "OVNFS secondmate home seed records and validates its instance id marker"
}

test_hc_ovnfs_spawn_creates_checkout_before_terminal() {
  local case_dir home project fakebin id keep fail_log ok_log out rc run_cwd expected
  case_dir="$TMP_ROOT/hc-ovnfs-order"
  home="$case_dir/home"
  project="$case_dir/project"
  mkdir -p "$home/projects" "$home/state" "$home/config" "$case_dir/fake" "$case_dir/state" \
    "$case_dir/root" "$case_dir/ovnfs-state"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  make_fake_ovnfs "$fakebin"
  make_fake_hc_spawn_stub "$fakebin"
  printf 'codex\n' > "$home/config/crew-harness"
  new_project "$project"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  for keep in 0 1; do
    id="hc-ovnfs-fail-$keep"
    fm_test_spawn_brief "$home" "$id"
    fail_log="$case_dir/hc-run-$id.log"
    : > "$fail_log"
    rc=0
    out=$(FM_HC_BIN="$fakebin/hc" HC_SESSION=fm-test FM_HC_KEEP_TASKS="$keep" \
      FAKE_HC_RUN_LOG="$fail_log" FAKE_OVNFS_FAIL_NEW=1 OVNFS_STATE="$case_dir/ovnfs-state" \
      fm_test_run_spawn "$home" "$project" "$fakebin" "$id" "$project" --backend hc --mode local-only --yolo off 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "keep=$keep: hc spawn succeeded though ovnfs new failed"
    [ ! -s "$fail_log" ] || fail "keep=$keep: hc terminal was created before ovnfs new failed: $out"
  done
  id=hc-ovnfs-ok
  fm_test_spawn_brief "$home" "$id"
  ok_log="$case_dir/hc-run-$id.log"
  : > "$ok_log"
  rc=0
  out=$(FM_HC_BIN="$fakebin/hc" HC_SESSION=fm-test FM_HC_KEEP_TASKS=0 \
    FAKE_HC_RUN_LOG="$ok_log" OVNFS_STATE="$case_dir/ovnfs-state" \
    fm_test_run_spawn "$home" "$project" "$fakebin" "$id" "$project" --backend hc --mode local-only --yolo off 2>&1) || rc=$?
  [ -s "$ok_log" ] || fail "hc spawn never created a terminal: $out"
  run_cwd=$(head -n 1 "$ok_log")
  expected="$(cd "$case_dir/root" && pwd -P)/$id"
  [ "$run_cwd" = "$expected" ] || fail "hc run --cwd was '$run_cwd', expected checkout '$expected'"
  [ "$run_cwd" != "$project" ] || fail "hc run --cwd was the primary checkout"
  [ "$(grep -c -- "new --name $id " "$FAKE_OVNFS_STATE/calls.log")" = 1 ] \
    || fail "hc spawn called ovnfs new more than once for $id"
  id=hc-ovnfs-create-fail
  fm_test_spawn_brief "$home" "$id"
  rc=0
  out=$(FM_HC_BIN="$fakebin/hc" HC_SESSION=fm-test FM_HC_KEEP_TASKS=0 \
    FAKE_HC_FAIL_RUN=1 FAKE_HC_RUN_LOG="$case_dir/hc-run-$id.log" OVNFS_STATE="$case_dir/ovnfs-state" \
    fm_test_run_spawn "$home" "$project" "$fakebin" "$id" "$project" --backend hc --mode local-only --yolo off 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "hc spawn succeeded though hc run failed"
  assert_contains "$out" "hc run failed" "hc create failure did not preserve the hc error"
  [ ! -e "$case_dir/root/$id" ] \
    || fail "failed hc create left its clean ovnfs checkout behind"
  pass "hc ovnfs spawn leases and validates the checkout before creating a terminal"
}

test_ovnfs_new_retries_transient_fusermount_eperm() {
  local case_dir home fakebin project state log out wt
  case_dir="$TMP_ROOT/ovnfs-retry-transient"
  home="$case_dir/home"
  project="$case_dir/project"
  mkdir -p "$home/config" "$case_dir/fake" "$case_dir/state" "$case_dir/root" "$case_dir/ovnfs-state"
  fakebin="$case_dir/fake"
  make_fake_ovnfs "$fakebin"
  new_project "$project"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  state="$case_dir/ovnfs-state"
  log="$state/serve.log"
  : > "$log"
  out=$(OVNFS_STATE="$state" FAKE_OVNFS_EPERM_ATTEMPTS=2 FAKE_OVNFS_SERVE_LOG="$log" \
    FM_WORKPLACE_OVNFS_RETRY_BACKOFF=0 \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t-retry' _ "$LIB" "$project" 2>"$case_dir/retry.stderr") \
    || fail "transient EPERM in stderr did not succeed after bounded retries: $out"
  wt=$out
  [ -d "$wt" ] || fail "transient retry returned unusable checkout '$wt'"
  assert_contains "$(cat "$case_dir/retry.stderr")" "fusermount3: mount failed: Operation not permitted" \
    "transient retry did not preserve the raw ovnfs stderr"
  [ "$(grep -c '^new ' "$FAKE_OVNFS_STATE/calls.log")" = 3 ] \
    || fail "transient EPERM did not retry up to the success on attempt 3"
  rm -f "$FAKE_OVNFS_STATE/eperm-attempts" "$FAKE_OVNFS_STATE/calls.log"
  : > "$log"
  out=$(OVNFS_STATE="$state" FAKE_OVNFS_EPERM_ATTEMPTS=1 FAKE_OVNFS_EPERM_STDERR=0 \
    FAKE_OVNFS_SERVE_LOG="$log" FM_WORKPLACE_OVNFS_RETRY_BACKOFF=0 \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t-retry-log' _ "$LIB" "$project" 2>"$case_dir/retry-log.stderr") \
    || fail "transient EPERM appended to serve.log did not succeed after retry: $out"
  wt=$out
  [ -d "$wt" ] || fail "serve.log retry returned unusable checkout '$wt'"
  assert_contains "$(cat "$case_dir/retry-log.stderr")" "ovnfs daemon transient error" \
    "serve.log-only retry did not preserve the raw ovnfs stderr"
  [ "$(grep -c '^new ' "$FAKE_OVNFS_STATE/calls.log")" = 2 ] \
    || fail "serve.log-only EPERM did not retry once before succeeding"
  pass "ovnfs new retries transient fusermount3 EPERM from stderr or serve.log"
}

test_ovnfs_new_persistent_fusermount_eperm_diagnoses_failure() {
  local case_dir home fakebin project state log out rc
  case_dir="$TMP_ROOT/ovnfs-retry-persistent"
  home="$case_dir/home"
  project="$case_dir/project"
  mkdir -p "$home/config" "$case_dir/fake" "$case_dir/state" "$case_dir/root" "$case_dir/ovnfs-state"
  fakebin="$case_dir/fake"
  make_fake_ovnfs "$fakebin"
  new_project "$project"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  state="$case_dir/ovnfs-state"
  log="$state/serve.log"
  : > "$log"
  rc=0
  out=$(OVNFS_STATE="$state" FAKE_OVNFS_EPERM_ATTEMPTS=999 FAKE_OVNFS_EPERM_STDERR=0 \
    FAKE_OVNFS_SERVE_LOG="$log" FM_WORKPLACE_OVNFS_RETRY_BACKOFF=0 \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t-eperm-persist' _ "$LIB" "$project" 2>&1) || rc=$?
  expect_code 1 "$rc" "persistent fusermount3 EPERM must still fail"
  [ "$(grep -c '^new ' "$FAKE_OVNFS_STATE/calls.log")" = 3 ] \
    || fail "persistent EPERM was not bounded to two retries"
  assert_contains "$out" "ovnfs daemon transient error" "raw ovnfs stderr was not preserved"
  assert_contains "$out" "serve.log" "persistent EPERM failure did not reference serve.log"
  assert_contains "$out" "fusermount3: mount failed: Operation not permitted" "persistent EPERM failure did not print the serve.log line"
  assert_contains "$out" "grep -E 'NoNewPrivs|Seccomp' /proc/self/status" "diagnostic omitted the status check"
  assert_contains "$out" "ls -l /dev/fuse /usr/bin/fusermount3" "diagnostic omitted the device check"
  assert_contains "$out" "findmnt -T" "diagnostic omitted the mount check"
  pass "persistent ovnfs new fusermount3 EPERM fails after bounded retries with serve.log diagnostics"
}

test_ovnfs_new_non_fuse_error_does_not_retry() {
  local case_dir home fakebin project state log out rc
  case_dir="$TMP_ROOT/ovnfs-no-retry"
  home="$case_dir/home"
  project="$case_dir/project"
  mkdir -p "$home/config" "$case_dir/fake" "$case_dir/state" "$case_dir/root" "$case_dir/ovnfs-state"
  fakebin="$case_dir/fake"
  make_fake_ovnfs "$fakebin"
  new_project "$project"
  export FAKE_OVNFS_STATE="$case_dir/state" FAKE_OVNFS_ROOT="$case_dir/root"
  state="$case_dir/ovnfs-state"
  log="$state/serve.log"
  printf '%s\n' 'fusermount3: mount failed: Operation not permitted' > "$log"
  rc=0
  out=$(OVNFS_STATE="$state" FAKE_OVNFS_FAIL_NEW=1 FM_WORKPLACE_OVNFS_RETRY_BACKOFF=0 \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t-daemon-fail' _ "$LIB" "$project" 2>&1) || rc=$?
  expect_code 1 "$rc" "daemon failure must fail"
  [ "$(grep -c '^new ' "$FAKE_OVNFS_STATE/calls.log")" = 1 ] \
    || fail "ordinary daemon error was retried because of an older serve.log EPERM line"
  assert_contains "$out" "ovnfs daemon unavailable" "daemon failure did not preserve stderr"
  assert_contains "$out" "ovnfs new failed" "daemon failure did not explain itself"
  assert_not_contains "$out" "findmnt -T" "non-EPERM failure printed fuse diagnostics"
  rm -f "$FAKE_OVNFS_STATE/calls.log"
  mkdir -p "$FAKE_OVNFS_ROOT/t-exists"
  rc=0
  out=$(OVNFS_STATE="$state" FM_WORKPLACE_OVNFS_RETRY_BACKOFF=0 \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$fakebin:$PATH" \
    /usr/bin/bash -c '. "$1"; fm_workplace_acquire "$2" t-exists' _ "$LIB" "$project" 2>&1) || rc=$?
  expect_code 1 "$rc" "checkout exists failure must fail"
  [ "$(grep -c '^new ' "$FAKE_OVNFS_STATE/calls.log")" = 1 ] \
    || fail "checkout exists error was retried"
  assert_contains "$out" "checkout exists" "checkout exists error did not preserve stderr"
  pass "ovnfs new does not retry non-fusermount errors"
}

fm_test_run \
  test_provider_resolution \
  test_ovnfs_failures_do_not_fall_back \
  test_branch_flow_and_import \
  test_release_checks \
  test_spawn_refuses_missing_instance_id \
  test_ovnfs_brief_and_provider_for_meta \
  test_originless_spawn_from_home_and_arbitrary_cwd \
  test_treehouse_explicit_provider \
  test_spawn_done_merge_teardown \
  test_secondmate_home_seed_records_instance_id \
  test_hc_ovnfs_spawn_creates_checkout_before_terminal \
  test_ovnfs_new_retries_transient_fusermount_eperm \
  test_ovnfs_new_persistent_fusermount_eperm_diagnoses_failure \
  test_ovnfs_new_non_fuse_error_does_not_retry
