# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

# --- 7. Wait for Argo CD and say what it deployed ------------------------------
# Until now this job ended once the Application existed, so a failed sync only
# showed up as an old site. Wait for the sync to settle, print what runs, and
# fail with the reason when it does not deploy. A sync that failed before this
# run and is not being retried is started again once.
ARGO_SYNC_FAILED=false
ARGO_WAIT_SECONDS="${ARGO_WAIT_SECONDS:-900}"

argo_summary() {   # argo_summary <application json>
  jq -r '"sync=\(.status.sync.status // "-") health=\(.status.health.status // "-") operation=\(.status.operationState.phase // "none")"
         + " images=\([.status.summary.images[]? | split("/") | last] | join(",") | if . == "" then "-" else . end)"' <<<"$1"
}

note_if_any() {   # note_if_any <title>: annotate stdin, unless it is empty
  local text
  text="$(cat)"
  [ -n "$text" ] && annotate "$1" <<<"$text"
  return 0
}

argo_sync_diagnostics() {   # argo_sync_diagnostics <application json>; never fails
  local app="$1" failed_jobs job
  { jq -r '.status.operationState.message // empty' <<<"$app" || true; } | note_if_any "Argo CD operation message"
  { jq -r '.status.operationState.syncResult.resources[]?
          | select((.status // "") != "Synced" or (.hookPhase // "") == "Failed" or (.hookPhase // "") == "Error")
          | "\(.kind)/\(.name) \(.hookType // "") \(.hookPhase // .status // "") \(.message // "")"' <<<"$app" || true; } \
    | note_if_any "Resources and hooks that did not sync"
  { jq -r '.status.resources[]? | select(.health and .health.status != "Healthy")
          | "\(.kind)/\(.name) \(.health.status) \(.health.message // "")"' <<<"$app" || true; } \
    | note_if_any "Unhealthy resources"
  { kubectl -n "$APP_NS" get pods -l app=axoview-api -o json 2>/dev/null \
      | jq -r '.items[] | "\(.metadata.name) \(.status.phase) " + ([.status.containerStatuses[]? | "\(.name): \(.state.waiting.reason // .state.terminated.reason // "running") \(.state.waiting.message // "" | .[0:160]) image=\(.image | split("/") | last)"] | join("; "))' \
      || true; } | note_if_any "API pods"
  failed_jobs="$({ kubectl -n "$APP_NS" get jobs -o json 2>/dev/null \
    | jq -r '.items[] | select([.status.conditions[]? | select(.type == "Failed" and .status == "True")] | length > 0) | .metadata.name' \
    || true; })"
  for job in $failed_jobs; do
    { kubectl -n "$APP_NS" logs "job/$job" --all-containers --tail=25 2>&1 || true; } | note_if_any "Failed job $job (last log lines)"
  done
  { kubectl -n "$APP_NS" get events --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -10 || true; } \
    | note_if_any "Warning events in $APP_NS"
  if [ "$ENV_NAME" = dev ]; then
    { kubectl -n "$ARGOCD_NS" logs -l app.kubernetes.io/name=argocd-image-updater --tail=300 2>&1 \
        | grep -iE 'level=(error|warn)' | tail -8 | cut -c1-400 || true; } | note_if_any "Image Updater errors"
  fi
  return 0
}

RESYNC_REQUESTED=false
DEGRADED_CHECKS=0
APP_JSON='{}'
deadline=$(( $(date +%s) + ARGO_WAIT_SECONDS ))
outcome=timeout
while [ "$(date +%s)" -lt "$deadline" ]; do
  APP_JSON="$(kubectl -n "$ARGOCD_NS" get application axoview -o json 2>/dev/null || echo '{}')"
  PHASE="$(jq -r '.status.operationState.phase // "none"' <<<"$APP_JSON")"
  FINISHED="$(jq -r '.status.operationState.finishedAt // ""' <<<"$APP_JSON")"
  SYNC="$(jq -r '.status.sync.status // "Unknown"' <<<"$APP_JSON")"
  HEALTH="$(jq -r '.status.health.status // "Unknown"' <<<"$APP_JSON")"
  PINS="$(jq '.spec.source.kustomize.images // [] | length' <<<"$APP_JSON")"
  # Argo CD removes the refresh annotation once it has compared the new
  # bundle; before that, Synced/Healthy may still describe the old release.
  if [ "$(jq -r '.metadata.annotations["argocd.argoproj.io/refresh"] // empty' <<<"$APP_JSON")" != "" ]; then
    sleep 5; continue
  fi
  if [ "$ENV_NAME" = dev ] && [ "$PINS" -eq 0 ]; then
    sleep 10; continue   # no release image set yet: nothing deployable
  fi
  case "$PHASE" in
    Running|Terminating) sleep 10; continue ;;
    Failed|Error)
      if [ -n "$FINISHED" ] && [[ "$FINISHED" > "$SYNC_STARTED" || "$FINISHED" == "$SYNC_STARTED" ]]; then
        outcome=failed; break
      fi
      if [ "$SYNC" = OutOfSync ] && [ "$RESYNC_REQUESTED" = false ]; then
        echo "The last sync ($FINISHED) failed and Argo CD is not retrying it: starting a new sync."
        kubectl -n "$ARGOCD_NS" patch application axoview --type merge \
          -p '{"operation":{"initiatedBy":{"username":"argocd-bootstrap"},"sync":{"syncStrategy":{"hook":{}}}}}' >/dev/null
        RESYNC_REQUESTED=true
      fi
      sleep 10; continue ;;
  esac
  if [ "$SYNC" = Synced ] && [ "$HEALTH" = Healthy ]; then
    outcome=deployed; break
  fi
  # Synced but Degraded with nothing running for 3 minutes: it will not heal.
  if [ "$SYNC" = Synced ] && [ "$HEALTH" = Degraded ]; then
    DEGRADED_CHECKS=$((DEGRADED_CHECKS + 1))
    [ "$DEGRADED_CHECKS" -ge 18 ] && { outcome=failed; break; }
  else
    DEGRADED_CHECKS=0
  fi
  sleep 10
done

# Report the state that decided the outcome; on a timeout, the latest one.
[ "$outcome" = timeout ] && APP_JSON="$(kubectl -n "$ARGOCD_NS" get application axoview -o json 2>/dev/null || echo '{}')"
SUMMARY="$(argo_summary "$APP_JSON")"
case "$outcome" in
  deployed)
    echo "::notice title=Argo CD $ENV_NAME::Deployed: $SUMMARY" ;;
  failed)
    echo "::error title=Argo CD $ENV_NAME::The sync failed: $SUMMARY. The warnings below say which resource or hook failed and why."
    argo_sync_diagnostics "$APP_JSON"
    ARGO_SYNC_FAILED=true ;;
  timeout)
    if [ "$ENV_NAME" = dev ] && [ "$(jq '.spec.source.kustomize.images // [] | length' <<<"$APP_JSON")" -eq 0 ]; then
      echo "::error title=Argo CD $ENV_NAME::No release image is set on the dev Application after $((ARGO_WAIT_SECONDS / 60)) minutes (Image Updater has not pinned one): $SUMMARY."
    else
      echo "::error title=Argo CD $ENV_NAME::Not deployed after $((ARGO_WAIT_SECONDS / 60)) minutes: $SUMMARY."
    fi
    argo_sync_diagnostics "$APP_JSON"
    ARGO_SYNC_FAILED=true ;;
esac

[ "$ALB_ROLLOUT_FAILED" = false ] && [ "$CANARY_FAILED" = false ] && [ "$ARGO_SYNC_FAILED" = false ] || exit 1
