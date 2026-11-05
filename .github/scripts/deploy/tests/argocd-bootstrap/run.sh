#!/usr/bin/env bash
# Tests for the last two stages of argocd-bootstrap.sh (60-application.sh,
# 70-wait-for-sync.sh): how the Application is created and how the wait reports
# a deploy, a failed sync or a timeout. No cluster or AWS account is needed:
#
#   bin/kubectl, bin/aws  stubs. `kubectl get application axoview -o json`
#                         returns cases/<case>/app.0.json, app.1.json, ... one
#                         per call (the last one repeats; MISSING = not found).
#                         Every call is logged to calls.log.
#   cases/<case>/case     ENV_NAME, PINNED (prod: overlays/prod pinned to a
#                         master release), EXIT (the expected exit code), and
#                         expectations, one per line:
#                           expect <text>   the output or calls.log contains it
#                           reject <text>   neither contains it
#
# `sleep` and `date +%s` share a fake clock, so the 15-minute wait runs in a
# second and the timeout cases are exact. Run: run.sh [case ...]
# shellcheck disable=SC2034,SC2329  # the stages read these variables and call these functions
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGES="$(cd "$HERE/../../bootstrap" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

run_case() {   # run_case <case dir> <work dir>: the stages' output on stdout
  local dir="$1" T="$2"
  (
    set -euo pipefail
    export T PATH="$HERE/bin:$PATH"
    eval "$(grep -E '^[A-Z_]+=[A-Za-z0-9_]*$' "$dir/case")"   # ENV_NAME, PINNED, ARGO_WAIT_SECONDS
    # The prod pin check (check-k8s-manifests.sh --require-master).
    ROOT="$T/root"; mkdir -p "$ROOT/.github/scripts/deploy"
    printf '#!/bin/sh\nexit %s\n' "$([ "${PINNED:-true}" = true ] && echo 0 || echo 1)" \
      > "$ROOT/.github/scripts/deploy/check-k8s-manifests.sh"
    chmod +x "$ROOT/.github/scripts/deploy/check-k8s-manifests.sh"
    export ENV_NAME ARGOCD_NS=argocd APP_NS=axoview AWS_REGION=ap-southeast-1
    ECR_REPOSITORY=axoview-backend ECR_FRONTEND_REPOSITORY=axoview-frontend
    REGISTRY=123.dkr.ecr.ap-southeast-1.amazonaws.com BUNDLE_URL=oci://x/axoview-deploy
    OVERLAY="overlays/$ENV_NAME" RUNTIME_CHANGED=false ALB_ROLLOUT_FAILED=false CANARY_FAILED=false
    tmp="$T/tmp"; mkdir -p "$tmp"
    echo 1700000000 > "$T/clock"
    sleep() { echo $(( $(cat "$T/clock") + ${1%s} )) > "$T/clock"; }
    date() {
      case "$*" in
        +%s) cat "$T/clock" ;;
        "-u +%Y-%m-%dT%H:%M:%SZ") echo 2026-11-01T00:00:00Z ;;
        *) command date "$@" ;;
      esac
    }
    annotate() { printf '::warning title=%s::%s\n' "$1" "$(tr '\n' '|')"; }
    trap 'echo "::error title=argocd-bootstrap.sh::Failed at ${BASH_SOURCE[0]##*/}:$LINENO: $BASH_COMMAND"' ERR
    # shellcheck source=/dev/null
    . "$STAGES/60-application.sh"
    # shellcheck source=/dev/null
    . "$STAGES/70-wait-for-sync.sh"
  )
}

failures=0
cases=("$@"); [ ${#cases[@]} -gt 0 ] || cases=("$HERE"/cases/*/)
for dir in "${cases[@]}"; do
  dir="${dir%/}"; [ -d "$dir" ] || dir="$HERE/cases/$dir"
  name="$(basename "$dir")"; T="$WORK/$name"
  mkdir -p "$T"; cp "$dir"/app.*.json "$T/"; : > "$T/calls.log"
  run_case "$dir" "$T" > "$T/out" 2>&1; code=$?
  if [ -n "${SHOW:-}" ]; then echo "== $name"; cat "$T/out"; grep -v "get application axoview -o json" "$T/calls.log"; fi
  want="$(sed -n 's/^EXIT=//p' "$dir/case")"
  problems=()
  [ "$code" = "${want:-0}" ] || problems+=("exit code $code, expected ${want:-0}")
  while IFS= read -r line; do
    case "$line" in
      "expect "*) grep -qF -- "${line#expect }" "$T/out" "$T/calls.log" || problems+=("missing: ${line#expect }") ;;
      "reject "*) ! grep -qF -- "${line#reject }" "$T/out" "$T/calls.log" || problems+=("unexpected: ${line#reject }") ;;
    esac
  done < "$dir/case"
  if [ ${#problems[@]} -eq 0 ]; then
    echo "ok   $name"
  else
    failures=$((failures + 1))
    echo "FAIL $name"; printf '     %s\n' "${problems[@]}"
    echo "     --- output"; sed 's/^/     | /' "$T/out"
    echo "     --- calls"; sed 's/^/     | /' "$T/calls.log"
  fi
done
[ "$failures" -eq 0 ] || { echo "$failures case(s) failed."; exit 1; }
