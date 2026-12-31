#!/usr/bin/env bash
# shellcheck shell=bash
# Workplace provider adapter for isolated task checkouts and secondmate homes.
# The resolved home config/workplace value selects ovnfs (default) or treehouse.
# FM_WORKPLACE_PROVIDER is an explicit test or experiment override. An invalid
# value and an unavailable selected provider fail explicitly; treehouse is never
# used as a silent fallback for ovnfs.

fm_workplace_config_dir() {
  local dir=
  if [ -n "${FM_CONFIG_OVERRIDE:-}" ]; then
    dir=$FM_CONFIG_OVERRIDE
  elif [ -n "${FM_HOME:-}" ]; then
    dir="$FM_HOME/config"
  elif [ -n "${CONFIG:-}" ]; then
    dir=$CONFIG
  else
    return 1
  fi
  printf '%s\n' "${dir%/}"
}

fm_workplace_config_file() {
  local dir
  dir=$(fm_workplace_config_dir 2>/dev/null) || return 1
  printf '%s/workplace\n' "$dir"
}

fm_workplace_provider() {
  local value='' source='' file=''
  if [ -n "${FM_WORKPLACE_PROVIDER:-}" ]; then
    value=$FM_WORKPLACE_PROVIDER
    source=FM_WORKPLACE_PROVIDER
  else
    file=$(fm_workplace_config_file 2>/dev/null || true)
    if [ -n "$file" ] && { [ -e "$file" ] || [ -L "$file" ]; }; then
      if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        echo "error: workplace config $file is not a readable regular file" >&2
        return 1
      fi
      value=$(sed -n '/^[[:space:]]*$/d; /^[[:space:]]*#/d; s/#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//; p; q' "$file" 2>/dev/null) || {
        echo "error: could not read workplace config $file" >&2
        return 1
      }
      source=$file
    fi
  fi
  case "$value" in
    '')
      value=ovnfs
      ;;
    ovnfs | treehouse)
      ;;
    *)
      echo "error: unknown workplace provider '$value'${source:+ from $source} (expected ovnfs or treehouse)" >&2
      return 1
      ;;
  esac
  printf '%s\n' "$value"
}

fm_workplace_provider_for_meta() { # <meta> [<legacy-default>]
  local meta=${1:-} legacy=${2:-treehouse} provider=
  if [ -n "$meta" ] && { [ -e "$meta" ] || [ -L "$meta" ]; }; then
    if [ ! -f "$meta" ] || [ ! -r "$meta" ]; then
      echo "error: task record $meta is not readable" >&2
      return 1
    fi
    provider=$(grep '^workplace=' "$meta" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
    if [ -n "$provider" ]; then
      case "$provider" in
        ovnfs | treehouse)
          printf '%s\n' "$provider"
          return 0
          ;;
        *)
          echo "error: unknown workplace provider '$provider' in $meta (expected ovnfs or treehouse)" >&2
          return 1
          ;;
      esac
    fi
    printf '%s\n' "$legacy"
    return 0
  fi
  fm_workplace_provider
}

fm_workplace_lookup_checkout_id() { # <path> [<source>]
  local wt=$1 source=${2:-} wt_real wt_raw source_real source_raw out id
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  command -v ovnfs >/dev/null 2>&1 || return 1
  command -v jq >/dev/null 2>&1 || return 1
  wt_raw=$wt
  wt_real=$(cd "$wt" 2>/dev/null && pwd -P) || return 1
  source_real=
  source_raw=$source
  if [ -n "$source" ]; then
    source_real=$(cd "$source" 2>/dev/null && pwd -P) || return 1
  fi
  out=$(ovnfs ls --json 2>/dev/null) || return 1
  id=$(printf '%s' "$out" | jq -r --arg p "$wt_real" --arg rawp "$wt_raw" \
    --arg src "$source_real" --arg rawsrc "$source_raw" '
    [.checkouts[]? | select((.path == $p or .path == $rawp)
      and ($src == "" or .source == $src or .source == $rawsrc))]
    | if length == 1 then .[0].id else empty end' 2>/dev/null) || return 1
  [ -n "$id" ] || return 1
  printf '%s\n' "$id"
}

fm_workplace_provider_for_path() { # <path>
  local path=${1:-} root roots=''
  [ -n "$path" ] || { fm_workplace_provider; return; }
  if [ -e "$path/state/.workplace-id" ] || [ -L "$path/state/.workplace-id" ]; then
    printf '%s\n' ovnfs
    return 0
  fi
  if [ -d "$path" ] && git -C "$path" config --local --get ovnfs.checkout >/dev/null 2>&1; then
    printf '%s\n' ovnfs
    return 0
  fi
  if [ -n "${OVNFS_MOUNT:-}" ]; then
    roots="${OVNFS_MOUNT%/}"$'\n'
  fi
  if [ -n "${HOME:-}" ]; then
    roots+="${HOME%/}/checkouts"
  fi
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    case "$path" in
      "$root"/*)
        printf '%s\n' ovnfs
        return 0
        ;;
    esac
  done <<EOF
$roots
EOF
  if fm_workplace_lookup_checkout_id "$path" >/dev/null 2>&1; then
    printf '%s\n' ovnfs
    return 0
  fi
  printf '%s\n' treehouse
}

fm_workplace_has_origin_config() { # <git-dir>
  # Resolved remote.origin.* variables cover Git's effective include/includeIf chain; raw headers are also detected in the worktree config and any included file Git names through another variable. Git cannot enumerate a variable-less included file, so an empty origin section that is its only content remains indistinguishable from absence and intentionally proceeds rather than reimplementing Git's config parser. Relative --show-origin paths are resolved against the repository, never the caller's cwd.
  local worktree=$1 config origin base='' seen=$'\n'
  git -C "$worktree" config --get-regexp '^remote\.origin\.' >/dev/null 2>&1 && return 0
  while IFS=$'\t' read -r origin _; do
    case $origin in file:*) config=${origin#file:} ;; *) continue ;; esac
    case $config in
      /*) ;;
      *)
        if [ -z "$base" ]; then
          base=$(git -C "$worktree" rev-parse --show-toplevel 2>/dev/null || git -C "$worktree" rev-parse --absolute-git-dir 2>/dev/null || true)
        fi
        [ -n "$base" ] || continue
        config="$base/$config"
        ;;
    esac
    [ -f "$config" ] || continue
    case $seen in *$'\n'"$config"$'\n'*) continue ;; esac
    seen+="$config"$'\n'
    awk '/^[[:space:]]*\[[[:space:]]*[Rr][Ee][Mm][Oo][Tt][Ee][[:space:]]+"origin"[[:space:]]*\][[:space:]]*([#;].*)?$/ || /^[[:space:]]*\[[[:space:]]*[Rr][Ee][Mm][Oo][Tt][Ee]\.origin[[:space:]]*\][[:space:]]*([#;].*)?$/ { found=1 } END { exit !found }' "$config" && return 0
  done < <(git -C "$worktree" config --list --show-origin 2>/dev/null || true)
  return 1
}

fm_workplace_default_branch() { # <dir>
  local dir=$1 ref branch
  ref=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    printf '%s\n' "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$dir" show-ref --verify --quiet "refs/heads/$branch"; then
      printf '%s\n' "$branch"
      return 0
    fi
  done
  return 1
}

fm_workplace_resolve_base_commit() { # <project> [<base-branch>] [<mode>]
  local project=$1 base=${2:-} mode=${3:-} default target expected actual config_dir
  local primary_rev ahead behind
  [ -d "$project" ] || {
    echo "error: workplace project '$project' is not a directory" >&2
    return 1
  }
  if ! fm_workplace_has_origin_config "$project"; then
    if [ -n "$base" ]; then
      echo "error: project $project has no origin remote, so an ovnfs checkout cannot start from base branch '$base'" >&2
      return 1
    fi
    actual=$(git -C "$project" rev-parse --verify --quiet 'HEAD^{commit}') || {
      echo "error: could not resolve a base commit for ovnfs checkout in $project" >&2
      return 1
    }
    printf '%s\n' "$actual"
    return 0
  fi
  if ! git -C "$project" fetch --quiet origin; then
    echo "error: could not fetch origin for $project; refusing an ovnfs checkout from a potentially stale base" >&2
    return 1
  fi
  if [ -n "$base" ]; then
    default=$base
  else
    if ! git -C "$project" remote set-head origin --auto >/dev/null 2>&1; then
      echo "error: could not resolve origin's current default branch for $project; refusing an ovnfs checkout from a potentially stale base" >&2
      return 1
    fi
    default=$(fm_workplace_default_branch "$project") || {
      echo "error: could not determine origin's default branch for $project; refusing an ovnfs checkout from a potentially stale base" >&2
      return 1
    }
  fi
  target="origin/$default"
  if ! git -C "$project" fetch --quiet origin "+refs/heads/$default:refs/remotes/origin/$default"; then
    echo "error: could not fetch '$target' for $project; refusing an ovnfs checkout from a potentially stale base" >&2
    return 1
  fi
  expected=$(git -C "$project" rev-parse --verify --quiet "$target^{commit}") || {
    echo "error: '$target' is not a commit for $project; refusing an ovnfs checkout from a potentially stale base" >&2
    return 1
  }
  config_dir=$(fm_workplace_config_dir 2>/dev/null || true)
  if [ -z "$base" ] && [ -n "$config_dir" ] && [ -e "$config_dir/spawn-base-primary-checkout" ]; then
    case "$mode" in
      no-mistakes | direct-PR | push-to-main) ;;
      *)
        primary_rev=$(git -C "$project" rev-parse --verify --quiet "refs/heads/$default^{commit}" 2>/dev/null || true)
        if [ -n "$primary_rev" ]; then
          ahead=$(git -C "$project" rev-list --count "$expected..$primary_rev" 2>/dev/null || echo 0)
          behind=$(git -C "$project" rev-list --count "$primary_rev..$expected" 2>/dev/null || echo 0)
          if [ "$ahead" -gt 0 ]; then
            if [ "$behind" -eq 0 ]; then
              expected=$primary_rev
            else
              echo "note: project $project: $default in the primary checkout has diverged from origin/$default (ahead by $ahead, behind by $behind); starting from origin's tip" >&2
            fi
          fi
        fi
        ;;
    esac
  fi
  actual=$(git -C "$project" rev-parse --verify --quiet "${expected}^{commit}") || {
    echo "error: could not resolve base commit '$expected' for $project" >&2
    return 1
  }
  printf '%s\n' "$actual"
}

fm_workplace_base_ref() { # <project> [<base-branch>]
  local project=$1 base=${2:-} rev sha
  if [ -n "$base" ]; then
    for rev in "refs/remotes/origin/$base" "refs/heads/$base" "$base"; do
      sha=$(git -C "$project" rev-parse --verify --quiet "${rev}^{commit}" 2>/dev/null) || continue
      printf '%s\n' "$sha"
      return 0
    done
    return 1
  fi
  for rev in refs/remotes/origin/HEAD HEAD; do
    sha=$(git -C "$project" rev-parse --verify --quiet "${rev}^{commit}" 2>/dev/null) || continue
    printf '%s\n' "$sha"
    return 0
  done
  return 1
}

fm_workplace_new_ovnfs() { # <project> <name> <commit>
  local project=$1 name=$2 commit=$3 path
  local serve_log state_dir backoff attempt=0 max_retries=2 err_file rc log_size cur_size new_log match_fuse=0 mount_target
  command -v ovnfs >/dev/null 2>&1 || {
    echo "error: ovnfs is selected as the workplace provider, but the ovnfs command was not found; install ovnfs or explicitly set config/workplace to treehouse (no automatic fallback)" >&2
    return 1
  }
  command -v jq >/dev/null 2>&1 || {
    echo "error: ovnfs is selected as the workplace provider, but jq is required to read checkout identities and was not found" >&2
    return 1
  }
  [ -n "$commit" ] || {
    echo "error: ovnfs checkout $name requires a base commit" >&2
    return 1
  }
  state_dir=${OVNFS_STATE:-${HOME:-}/.local/state/ovnfs}
  serve_log="${state_dir%/}/serve.log"
  backoff=${FM_WORKPLACE_OVNFS_RETRY_BACKOFF:-1}
  case "$backoff" in '' | *[!0-9.]*) backoff=1 ;; esac
  err_file=$(mktemp "${TMPDIR:-/tmp}/fm-ovnfs-new.XXXXXX") || {
    echo "error: could not create a temporary file to capture ovnfs new output" >&2
    return 1
  }
  while :; do
    log_size=0
    if [ -r "$serve_log" ]; then
      log_size=$(wc -c < "$serve_log" 2>/dev/null | tr -d '[:space:]') || log_size=0
      case "$log_size" in '' | *[!0-9]*) log_size=0 ;; esac
    fi
    : > "$err_file"
    rc=0
    path=$(ovnfs new --name "$name" --rev "$commit" "$project" 2>"$err_file") || rc=$?
    [ ! -s "$err_file" ] || cat "$err_file" >&2
    [ "$rc" -ne 0 ] || break
    new_log=
    if [ -r "$serve_log" ]; then
      cur_size=$(wc -c < "$serve_log" 2>/dev/null | tr -d '[:space:]') || cur_size=0
      case "$cur_size" in '' | *[!0-9]*) cur_size=0 ;; esac
      if [ "$cur_size" -gt "$log_size" ]; then
        new_log=$(tail -c +$((log_size + 1)) "$serve_log" 2>/dev/null || true)
      fi
    fi
    match_fuse=0
    if grep -Fq 'fusermount3: mount failed: Operation not permitted' "$err_file" 2>/dev/null ||
      printf '%s' "$new_log" | grep -Fq 'fusermount3: mount failed: Operation not permitted'; then
      match_fuse=1
    fi
    if [ "$match_fuse" = 1 ] && [ -e /dev/fuse ] && command -v fusermount3 >/dev/null 2>&1 &&
      [ "$attempt" -lt "$max_retries" ]; then
      attempt=$((attempt + 1))
      [ "$backoff" = 0 ] || sleep "$backoff"
      continue
    fi
    break
  done
  rm -f "$err_file"
  if [ "$rc" -ne 0 ]; then
    echo "error: ovnfs new failed for checkout '$name' from $project; ensure the ovnfs daemon is running and retry (no automatic treehouse fallback)" >&2
    if [ "$match_fuse" = 1 ]; then
      echo "diagnostic: fusermount3 EPERM persisted; recent matching lines from $serve_log:" >&2
      if [ -r "$serve_log" ]; then
        tail -n 20 "$serve_log" 2>/dev/null | grep -E 'fusermount3|Operation not permitted' | tail -n 5 >&2 || true
      fi
      mount_target=${OVNFS_MOUNT:-${HOME:-}/checkouts}
      echo "diagnostic: inspect immediately: grep -E 'NoNewPrivs|Seccomp' /proc/self/status; ls -l /dev/fuse /usr/bin/fusermount3; findmnt -T $mount_target" >&2
    fi
    return 1
  fi
  [ -n "$path" ] && [ -d "$path" ] || {
    echo "error: ovnfs new reported no usable checkout path for '$name' from $project" >&2
    return 1
  }
  printf '%s\n' "$path"
}

fm_workplace_acquire() { # <project> <name> [<base-branch>] [<mode>]
  local project=$1 id=$2 base=${3:-} mode=${4:-} provider commit
  provider=$(fm_workplace_provider) || return 1
  case "$provider" in
    treehouse)
      command -v treehouse >/dev/null 2>&1 || {
        echo "error: treehouse is selected as the workplace provider, but the treehouse command was not found" >&2
        return 1
      }
      if [ -n "${SPAWN_TREEHOUSE_ROOT:-}" ]; then
        ( cd "$project" && treehouse --root "$SPAWN_TREEHOUSE_ROOT" get --lease --lease-holder "$id" )
      else
        ( cd "$project" && treehouse get --lease --lease-holder "$id" )
      fi
      ;;
    ovnfs)
      commit=$(fm_workplace_resolve_base_commit "$project" "$base" "$mode") || return 1
      fm_workplace_new_ovnfs "$project" "$id" "$commit"
      ;;
    *)
      echo "error: unknown workplace provider '$provider'" >&2
      return 1
      ;;
  esac
}

fm_workplace_acquire_home() { # <project> <name>
  local project=$1 id=$2 provider commit
  provider=$(fm_workplace_provider) || return 1
  case "$provider" in
    treehouse)
      fm_workplace_acquire "$project" "$id"
      ;;
    ovnfs)
      commit=$(git -C "$project" rev-parse --verify --quiet 'HEAD^{commit}') || {
        echo "error: could not resolve a base commit for ovnfs home $id in $project" >&2
        return 1
      }
      fm_workplace_new_ovnfs "$project" "$id" "$commit"
      ;;
    *)
      echo "error: unknown workplace provider '$provider'" >&2
      return 1
      ;;
  esac
}

fm_workplace_prepare_branch() { # <worktree> <branch>
  local wt=$1 branch=$2 status current
  [ -n "$wt" ] && [ -d "$wt" ] || {
    echo "error: workplace checkout '$wt' is missing" >&2
    return 1
  }
  [ -n "$branch" ] || return 0
  git check-ref-format --branch "$branch" >/dev/null 2>&1 || {
    echo "error: invalid task branch '$branch'" >&2
    return 1
  }
  status=$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null) || {
    echo "error: could not inspect ovnfs checkout $wt before preparing branch $branch" >&2
    return 1
  }
  if [ -n "$status" ]; then
    echo "error: ovnfs checkout $wt is not clean before preparing branch $branch" >&2
    return 1
  fi
  current=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  if [ "$current" = "$branch" ]; then
    return 0
  fi
  if git -C "$wt" show-ref --verify --quiet "refs/heads/$branch"; then
    git -C "$wt" checkout -q "$branch" -- || {
      echo "error: could not switch ovnfs checkout $wt to existing branch $branch" >&2
      return 1
    }
  else
    git -C "$wt" checkout -q -b "$branch" -- || {
      echo "error: could not create branch $branch in ovnfs checkout $wt" >&2
      return 1
    }
  fi
  current=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  [ "$current" = "$branch" ] || {
    echo "error: ovnfs checkout $wt did not switch to branch $branch" >&2
    return 1
  }
}

fm_workplace_instance_id() { # <project> <name> <path>
  local project=$1 name=$2 wt=$3 project_real project_raw wt_real wt_raw id
  command -v ovnfs >/dev/null 2>&1 || return 1
  command -v jq >/dev/null 2>&1 || return 1
  project_raw=$project
  project_real=$(cd "$project" 2>/dev/null && pwd -P) || return 1
  wt_raw=$wt
  wt_real=$(cd "$wt" 2>/dev/null && pwd -P) || return 1
  id=$(ovnfs ls --json 2>/dev/null | jq -r --arg n "$name" --arg src "$project_real" --arg rawsrc "$project_raw" \
    --arg p "$wt_real" --arg rawp "$wt_raw" \
    '[.checkouts[]? | select(.name == $n
      and (.source == $src or .source == $rawsrc)
      and (.path == $p or .path == $rawp))]
     | if length == 1 then .[0].id else empty end' 2>/dev/null) || return 1
  [ -n "$id" ] || return 1
  printf '%s\n' "$id"
}

fm_workplace_ovnfs_checkout_id() { # <project> <path>
  local project=$1 wt=$2 id
  id=$(fm_workplace_lookup_checkout_id "$wt" "$project") || return 1
  printf '%s\n' "$id"
}

fm_workplace_recorded_id() { # <meta-or-marker>
  local meta=$1 line value count
  [ -n "$meta" ] && [ -f "$meta" ] && [ -r "$meta" ] || return 1
  count=$(grep -c '^[[:space:]]*workplace_id=' "$meta" 2>/dev/null || true)
  if [ "$count" -gt 0 ]; then
    [ "$count" -eq 1 ] || return 1
    line=$(grep '^[[:space:]]*workplace_id=' "$meta" | head -n 1)
    value=${line#*=}
    value=$(printf '%s' "$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  else
    value=$(awk 'NF { n++; line=$0 } END { if (n == 1) print line; else exit 1 }' "$meta" 2>/dev/null) || return 1
    value=$(printf '%s' "$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$value" in '' | *=*) return 1 ;; esac
  fi
  [ -n "$value" ] || return 1
  printf '%s\n' "$value"
}

fm_workplace_required_id() { # <meta-or-marker> <label>
  local meta=$1 label=${2:-record} id
  id=$(fm_workplace_recorded_id "$meta") || {
    echo "error: $label has no readable recorded ovnfs workplace_id" >&2
    return 1
  }
  printf '%s\n' "$id"
}

fm_workplace_owns() { # <project> <wt> <name> <expected-instance-id> [<provider>]
  local project=$1 wt=$2 id=$3 expected=${4:-} provider=${5:-} current
  [ -n "$provider" ] || provider=$(fm_workplace_provider_for_path "$wt")
  case "$provider" in
    ovnfs)
      [ -n "$expected" ] || {
        echo "error: ovnfs checkout $id ownership requires a recorded instance id" >&2
        return 1
      }
      current=$(fm_workplace_instance_id "$project" "$id" "$wt") || {
        echo "error: ovnfs checkout $wt ($id) is not registered to source $project" >&2
        return 1
      }
      if [ "$current" != "$expected" ]; then
        echo "error: ovnfs checkout $id instance changed (recorded $expected, found $current); refusing" >&2
        return 1
      fi
      return 0
      ;;
    treehouse)
      [ "$(basename "$wt")" = "$(basename "$project")" ] || return 1
      [ -f "$(dirname "$(dirname "$wt")")/treehouse-state.json" ] || return 1
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

fm_workplace_validate_home() { # <source> <home> <name> <marker> [<record>]
  local source=$1 home=$2 name=$3 marker=$4 record=${5:-} record_provider='' provider expected record_id current
  if [ -n "$record" ] && { [ -e "$record" ] || [ -L "$record" ]; }; then
    record_provider=$(fm_workplace_provider_for_meta "$record") || return 1
  fi
  provider=$(fm_workplace_provider_for_path "$home") || return 1
  if [ "$record_provider" = ovnfs ] || [ "$provider" = ovnfs ]; then
    if [ -n "$record_provider" ] && [ "$record_provider" != ovnfs ]; then
      echo "error: record $record names workplace=$record_provider, but firstmate home $home is an ovnfs checkout" >&2
      return 1
    fi
    expected=$(fm_workplace_required_id "$marker" "firstmate home $home") || return 1
    if [ -n "$record" ] && { [ -e "$record" ] || [ -L "$record" ]; }; then
      record_id=$(fm_workplace_required_id "$record" "firstmate record $record") || return 1
      if [ "$record_id" != "$expected" ]; then
        echo "error: firstmate home $home marker id $expected differs from recorded workplace_id $record_id in $record" >&2
        return 1
      fi
    fi
    current=$(fm_workplace_instance_id "$source" "$name" "$home") || {
      echo "error: firstmate home $home ($name) is not registered to source $source in ovnfs" >&2
      return 1
    }
    if [ "$current" != "$expected" ]; then
      echo "error: firstmate home $home instance changed (recorded $expected, found $current); refusing" >&2
      return 1
    fi
  fi
}

fm_workplace_tracking_ref() { # <task-id>
  local id=$1
  printf 'refs/remotes/ovnfs/%s\n' "$id"
}

fm_workplace_cleanup_tracking_ref() { # <project> <task-id>
  local project=$1 id=$2 ref
  [ -n "$project" ] && [ -d "$project" ] || return 0
  ref=$(fm_workplace_tracking_ref "$id")
  git -C "$project" update-ref -d "$ref" >/dev/null 2>&1 || true
}

fm_workplace_prepare_release_ref() { # <project> <wt> <task-id>
  local project=$1 wt=$2 id=$3 head ref fetched
  head=$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || return 0
  if git -C "$project" branch --contains "$head" 2>/dev/null | grep -q .; then
    return 0
  fi
  ref=$(fm_workplace_tracking_ref "$id")
  if ! git -C "$project" fetch -q --force "$wt" "HEAD:$ref" 2>/dev/null; then
    fm_workplace_cleanup_tracking_ref "$project" "$id"
    echo "error: could not make ovnfs checkout HEAD $head reachable in $project before release" >&2
    return 1
  fi
  fetched=$(git -C "$project" rev-parse --verify --quiet "$ref^{commit}") || {
    fm_workplace_cleanup_tracking_ref "$project" "$id"
    echo "error: fetched ovnfs checkout HEAD has no resolvable commit in $project" >&2
    return 1
  }
  if [ "$fetched" != "$head" ]; then
    fm_workplace_cleanup_tracking_ref "$project" "$id"
    echo "error: fetched ovnfs checkout HEAD $fetched differs from checkout HEAD $head; refusing release" >&2
    return 1
  fi
}

fm_workplace_fetch_branch() { # <meta> <project> <branch> <expected-sha>
  local meta=$1 project=$2 branch=$3 expected=${4:-} provider wt id ref fetched
  provider=$(fm_workplace_provider_for_meta "$meta") || return 1
  [ "$provider" = ovnfs ] || return 0
  [ -n "$expected" ] || {
    echo "error: no expected commit supplied for branch $branch" >&2
    return 1
  }
  git check-ref-format --branch "$branch" >/dev/null 2>&1 || {
    echo "error: invalid task branch '$branch'" >&2
    return 1
  }
  wt=$(grep '^worktree=' "$meta" 2>/dev/null | head -n 1 | cut -d= -f2- || true)
  [ -n "$wt" ] && [ -d "$wt" ] || {
    echo "error: task record names no reachable worktree to fetch branch $branch from" >&2
    return 1
  }
  id=${meta##*/}
  id=${id%.meta}
  [ -n "$id" ] || {
    echo "error: could not derive task id from record $meta" >&2
    return 1
  }
  ref=$(fm_workplace_tracking_ref "$id")
  if ! git -C "$project" fetch -q --force "$wt" "refs/heads/$branch:$ref" 2>/dev/null; then
    fm_workplace_cleanup_tracking_ref "$project" "$id"
    echo "error: could not fetch branch $branch from ovnfs checkout $wt" >&2
    return 1
  fi
  fetched=$(git -C "$project" rev-parse --verify --quiet "$ref^{commit}") || {
    fm_workplace_cleanup_tracking_ref "$project" "$id"
    echo "error: fetched ovnfs branch $branch has no resolvable commit" >&2
    return 1
  }
  if [ "$fetched" != "$expected" ]; then
    fm_workplace_cleanup_tracking_ref "$project" "$id"
    echo "error: branch $branch in ovnfs checkout $wt points at $fetched, not recorded head $expected; refusing" >&2
    return 1
  fi
}

fm_workplace_import_local_branch() { # <project> <branch> <expected-sha>
  local project=$1 branch=$2 expected=$3 existing
  [ -n "$expected" ] || {
    echo "error: no expected commit supplied for branch $branch" >&2
    return 1
  }
  existing=$(git -C "$project" rev-parse --verify --quiet "refs/heads/$branch^{commit}" || true)
  if [ -n "$existing" ]; then
    if [ "$existing" != "$expected" ]; then
      echo "error: branch $branch already exists at $existing, not recorded head $expected; refusing to overwrite" >&2
      return 1
    fi
    return 0
  fi
  git -C "$project" update-ref "refs/heads/$branch" "$expected" "" || {
    echo "error: branch $branch appeared while importing $expected; refusing" >&2
    return 1
  }
}

fm_workplace_release() { # <project> <wt> <name> <force> [<expected-instance-id>] [<provider>]
  local project=$1 wt=$2 id=$3 force=${4:-0} expected=${5:-} provider=${6:-} current dirty
  [ -n "$provider" ] || provider=$(fm_workplace_provider_for_path "$wt")
  case "$provider" in
    treehouse)
      command -v treehouse >/dev/null 2>&1 || {
        echo "error: treehouse command not found; cannot return $wt" >&2
        return 1
      }
      ( cd "$project" && treehouse return --force "$wt" )
      ;;
    ovnfs)
      [ -n "$expected" ] || {
        echo "error: ovnfs checkout $id release requires a recorded instance id" >&2
        return 1
      }
      command -v ovnfs >/dev/null 2>&1 || {
        echo "error: ovnfs command not found; cannot remove checkout $id" >&2
        return 1
      }
      current=$(fm_workplace_instance_id "$project" "$id" "$wt") || {
        echo "error: ovnfs checkout $wt ($id) is no longer present or does not match source $project" >&2
        return 1
      }
      if [ "$current" != "$expected" ]; then
        echo "error: ovnfs checkout $id instance changed (recorded $expected, found $current); refusing to remove" >&2
        return 1
      fi
      case "$force" in
        1 | true | yes | --force) ;;
        *)
          dirty=$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null) || {
            echo "error: could not inspect ovnfs checkout $wt for uncommitted changes; refusing to remove" >&2
            return 1
          }
          if [ -n "$dirty" ]; then
            echo "error: ovnfs checkout $wt has uncommitted changes; refusing to remove without explicit discard" >&2
            return 1
          fi
          ;;
      esac
      if [ "$force" = 1 ] || [ "$force" = true ] || [ "$force" = yes ] || [ "$force" = --force ]; then
        ovnfs rm "$id" --if-id "$current" --force || {
          echo "error: ovnfs rm --if-id $current --force failed for checkout $id" >&2
          return 1
        }
      else
        ovnfs rm "$id" --if-id "$current" || {
          echo "error: ovnfs rm --if-id $current failed for checkout $id (unlanded commits require an authorized discard)" >&2
          return 1
        }
      fi
      ;;
    *)
      echo "error: unknown workplace provider '$provider'" >&2
      return 1
      ;;
  esac
}
