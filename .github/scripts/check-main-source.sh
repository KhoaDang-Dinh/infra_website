#!/usr/bin/env bash
# Only these branches may be merged into main (and so reach prod):
#
#   dev              the normal release path
#   fix/*, hotfix/*  fixes that cannot wait for the next dev release
#   promote/prod-*   pull requests opened by Promote dev to prod
#
#   check-main-source.sh branch <head-ref> [<head-repo> <base-repo>]
#       Pull request check: is this source branch allowed into main?
#   check-main-source.sh commit <sha>
#       Deploy-time check: did <sha> reach main through a merged pull request
#       from an allowed branch? Needs GITHUB_TOKEN (pull-requests: read).
#
# This repository is private on the free plan, where GitHub cannot make a
# check required, so the pull request check alone cannot block a merge. The
# commit check is what enforces it: the prod deploy workflows run it and stop
# when main's head came from anywhere else, including a direct push.
set -euo pipefail

ALLOWED="dev, fix/*, hotfix/*, promote/prod-*"

allowed() {
  case "$1" in
    dev | fix/?* | hotfix/?* | promote/prod-?*) return 0 ;;
    *) return 1 ;;
  esac
}

refuse() {
  echo "::error title=Not allowed into main::$1 Only $ALLOWED may be merged into main; merge features into dev first."
  exit 1
}

case "${1:-}" in
  branch)
    REF="${2:?usage: check-main-source.sh branch <head-ref> [<head-repo> <base-repo>]}"
    if [ -n "${3:-}" ] && [ "$3" != "${4:-}" ]; then
      refuse "Pull requests into main must come from a branch of this repository, not $3."
    fi
    allowed "$REF" || refuse "Branch '$REF' cannot be merged into main."
    echo "Branch '$REF' may be merged into main."
    ;;

  commit)
    SHA="${2:?usage: check-main-source.sh commit <sha>}"
    : "${GITHUB_TOKEN:?GITHUB_TOKEN is required}" "${GITHUB_REPOSITORY:?}"
    API="${GITHUB_API_URL:-https://api.github.com}"
    # The commit-to-PR link can lag a few seconds behind the merge.
    for attempt in 1 2 3 4 5; do
      PRS="$(curl -fsS -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
        "$API/repos/$GITHUB_REPOSITORY/commits/$SHA/pulls")"
      MERGED="$(jq -c --arg repo "$GITHUB_REPOSITORY" \
        '[.[] | select(.base.ref == "main" and .merged_at != null and .head.repo.full_name == $repo)]' <<<"$PRS")"
      [ "$(jq length <<<"$MERGED")" -gt 0 ] && break
      [ "$attempt" -lt 5 ] && sleep 6
    done
    [ "$(jq length <<<"$MERGED")" -gt 0 ] ||
      refuse "Commit ${SHA:0:12} on main did not come from a merged pull request (direct push?)."
    while read -r number ref; do
      allowed "$ref" || refuse "Commit ${SHA:0:12} on main came from pull request #$number, branch '$ref'. Revert it on main to deploy prod again."
      echo "Commit ${SHA:0:12} on main came from #$number ($ref): allowed."
    done < <(jq -r '.[] | "\(.number) \(.head.ref)"' <<<"$MERGED")
    ;;

  *)
    echo "usage: check-main-source.sh branch <head-ref> [<head-repo> <base-repo>] | commit <sha>" >&2
    exit 2
    ;;
esac
