#!/usr/bin/env bash
set -u
export LC_ALL=C

mode=condition
if [ "${1-}" = --detail ]; then
  mode=detail
  shift
fi
project=${1-}
case "$project" in
  ''|*[!A-Za-z0-9._%~-]*) exit 2 ;;
esac

raw=$(glab api "projects/$project/pipelines?ref=main&per_page=1" 2>/dev/null) || exit 2

if [ "$mode" = detail ]; then
  detail=$(printf '%s' "$raw" | jq -er '
    if type == "array" then
      if length == 0 then
        "no pipeline on main"
      else
        .[0] | "pipeline=\(.id // 0) status=\(.status // "unknown") ref=\(.ref // "unknown") url=\(.web_url // "")"
      end
    else
      error("unexpected response")
    end') || exit 2
  printf 'project=%s %s\n' "$project" "$detail"
  exit 0
fi

status=$(printf '%s' "$raw" | jq -er '
  if type == "array" then
    if length == 0 then
      ""
    else
      .[0] | if (.status | type) == "string" then .status else error("missing status") end
    end
  else
    error("unexpected response")
  end') || exit 2

[ "$status" = failed ] && exit 0
exit 1
