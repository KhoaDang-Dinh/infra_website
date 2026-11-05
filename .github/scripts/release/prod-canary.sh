#!/usr/bin/env bash
# The follow-latest API canary's two scheduled jobs (.github/workflows/prod-canary.yml,
# docs/breaking-changes.md "Canary that follows the latest release"):
#
#   prod-canary.sh follow   move the canary pod to the newest master-<sha> build
#   prod-canary.sh bake     after a clean bake, ask for the promotion PR
#
# follow: when ECR has a newer master build than the canary runs, roll the
# canary Deployment to it. The rollout adds the new pod before removing the
# old one, and a pod counts as Ready only once the ALB sees it healthy, so the
# canary's traffic share never lands on a pod that does not work. A build that
# does not turn healthy in 10 minutes is rolled back and recorded as `failed`,
# and is not retried. The served release is recorded as `image` once healthy;
# that change time starts its bake.
#
# bake: the canary's release is proposed for promotion (promote-to-prod.yml
# with release=<tag>) once ALL hold:
#   - the stored weight is above 0 and the canary pod runs `image`, rolled out;
#   - `image` differs from what prod's stable pods run (overlay on main) and
#     was neither aborted nor already proposed;
#   - it has served at this weight for CANARY_BAKE_MINUTES (default 60);
#   - no canary alarm is in ALARM now or went to ALARM since the bake started;
#   - the canary served at least CANARY_MIN_REQUESTS (default 50) requests;
#   - the frontend image of the same release exists in ECR.
#
# Needs: kubectl (configured), aws, jq, python3; AWS_REGION, ENV_NAME,
# ECR_REPOSITORY, ECR_FRONTEND_REPOSITORY, API_CANARY_TARGET_GROUP_ARN,
# API_LOAD_BALANCER_ARN_SUFFIX, CANARY_FOLLOW_LATEST; for bake also
# GITHUB_TOKEN and GITHUB_REPOSITORY (to dispatch the promote workflow).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=canary-lib.sh
. "$HERE/canary-lib.sh"

MODE="${1:-}"
ENV_NAME="${ENV_NAME:-prod}"
APP_NS="${APP_NS:-axoview}"
CANARY=axoview-api-canary
BAKE_MINUTES="${CANARY_BAKE_MINUTES:-60}"
MIN_REQUESTS="${CANARY_MIN_REQUESTS:-50}"
NOW="${CANARY_NOW:-$(date +%s)}"   # overridable for tests
RELEASE_RE='^master-[0-9a-f]{40}$'

if [ "${CANARY_FOLLOW_LATEST:-false}" != true ]; then
  echo "Follow-latest canary is off for $ENV_NAME (canary_follow_latest); nothing to do."
  exit 0
fi

summary() { echo "$*" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }

canary_image_tag() { canary_current_tag; }

canary_rolled_out() {
  kubectl -n "$APP_NS" get deployment "$CANARY" -o json 2>/dev/null | jq -e '
    (.status.observedGeneration == .metadata.generation)
    and ((.status.updatedReplicas // 0) == (.spec.replicas // 0))
    and ((.status.availableReplicas // 0) >= (.spec.replicas // 0))' >/dev/null
}

follow() {
  local current latest failed weight registry
  registry="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
  if ! kubectl -n "$APP_NS" get deployment "$CANARY" >/dev/null 2>&1; then
    # A new cluster: create the canary once the stable API runs.
    if ! stable_api_exists; then
      echo "::notice title=Canary::The stable API is not running yet; the canary is created once it is."
      return 0
    fi
    latest="$(newest_master_tag "$ECR_REPOSITORY")"
    if [ -z "$latest" ]; then
      echo "No master-<sha> release in $ECR_REPOSITORY yet; the canary starts with the first one."
      return 0
    fi
    if REGISTRY="$registry" canary_deploy "$latest"; then
      canary_param_set "$ENV_NAME" image "$latest"
      echo "::notice title=Canary created::The canary serves $latest at the stored weight ($(canary_param "$ENV_NAME" weight)%); its bake starts now."
      summary "- Canary created on \`$latest\`."
      return 0
    fi
    echo "::error title=Canary::The new canary ($latest) did not become healthy in the ALB within 10 minutes."
    return 1
  fi
  current="$(canary_image_tag)"
  latest="$(newest_master_tag "$ECR_REPOSITORY")"
  failed="$(canary_param "$ENV_NAME" failed)"
  weight="$(canary_param "$ENV_NAME" weight)"

  if [ -z "$latest" ]; then
    echo "No master-<sha> release in $ECR_REPOSITORY yet."
    return 0
  fi
  if [ "$latest" = "$current" ]; then
    # Record the served release if the record is missing or stale.
    if canary_rolled_out; then canary_param_set "$ENV_NAME" image "$current"; fi
    echo "Canary already runs the newest release $latest (weight ${weight}%)."
    summary "- Canary runs the newest release \`$latest\` at ${weight}%."
    return 0
  fi
  if [ "$latest" = "$failed" ]; then
    echo "Newest release $latest never turned healthy on the canary earlier; staying on ${current:-none} until a newer build."
    summary "- Skipped \`$latest\`: its canary pod never turned healthy. Staying on \`${current:-none}\`."
    return 0
  fi

  echo "Moving the canary from ${current:-none} to $latest (weight ${weight}%)."
  kubectl -n "$APP_NS" set image "deployment/$CANARY" "api=$registry/$ECR_REPOSITORY:$latest" >/dev/null
  if kubectl -n "$APP_NS" rollout status "deployment/$CANARY" --timeout=10m; then
    canary_param_set "$ENV_NAME" image "$latest"
    echo "::notice title=Canary moved::The canary now serves $latest at ${weight}% of /api; its bake starts now."
    summary "- Canary moved to \`$latest\` at ${weight}%; bake started."
  else
    kubectl -n "$APP_NS" rollout undo "deployment/$CANARY" >/dev/null || true
    kubectl -n "$APP_NS" rollout status "deployment/$CANARY" --timeout=5m >/dev/null || true
    canary_param_set "$ENV_NAME" failed "$latest"
    echo "::error title=Canary build unhealthy::$latest did not become healthy in the ALB within 10 minutes; the canary is back on ${current:-its previous release} and $latest will not be retried."
    summary "- \`$latest\` never turned healthy on the canary: rolled back to \`${current:-previous}\`."
    return 1
  fi
}

stable_tag() {
  python3 - "${OVERLAY_FILE:-deploy/k8s/overlays/$ENV_NAME/kustomization.yaml}" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1])) or {}
for image in doc.get("images") or []:
    if image.get("name") == "axoview-api":
        print(image.get("newTag", ""))
        break
PY
}

canary_alarm_names() {
  printf '%s\n' "axoview-$ENV_NAME-canary-errors" "axoview-$ENV_NAME-canary-latency" "axoview-$ENV_NAME-canary-no-healthy-pod"
}

iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# alarms_clean <since epoch>: no canary alarm in ALARM now, none went to ALARM since.
alarms_clean() {
  local since_iso name state went
  since_iso="$(iso "$1")"
  while read -r name; do
    state="$(aws cloudwatch describe-alarms --region "$AWS_REGION" --alarm-names "$name" \
      --query 'MetricAlarms[0].StateValue' --output text 2>/dev/null || echo UNKNOWN)"
    if [ "$state" = ALARM ]; then
      echo "Canary alarm $name is in ALARM."
      return 1
    fi
    went="$(aws cloudwatch describe-alarm-history --region "$AWS_REGION" --alarm-name "$name" \
      --history-item-type StateUpdate --start-date "$since_iso" \
      --query "length(AlarmHistoryItems[?contains(HistorySummary, 'to ALARM')])" --output text 2>/dev/null || echo 0)"
    if [ "${went:-0}" != 0 ]; then
      echo "Canary alarm $name went to ALARM during the bake."
      return 1
    fi
  done < <(canary_alarm_names)
}

# canary_requests <since epoch>: requests the canary target group served since then.
canary_requests() {
  local tg_suffix="targetgroup/${API_CANARY_TARGET_GROUP_ARN##*:targetgroup/}"
  aws cloudwatch get-metric-statistics --region "$AWS_REGION" --namespace AWS/ApplicationELB \
    --metric-name RequestCount --statistics Sum --period 3600 \
    --dimensions "Name=TargetGroup,Value=$tg_suffix" "Name=LoadBalancer,Value=$API_LOAD_BALANCER_ARN_SUFFIX" \
    --start-time "$(iso "$1")" --end-time "$(iso "$NOW")" \
    --query 'sum(Datapoints[].Sum)' --output text 2>/dev/null | awk '{printf "%d\n", ($1 == "None" || $1 == "") ? 0 : $1}'
}

dispatch_promotion() {
  local status
  status="$(curl -sS -o /dev/null -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$GITHUB_REPOSITORY/actions/workflows/promote-to-prod.yml/dispatches" \
    -d "$(jq -cn --arg release "$1" --arg note "$2" '{ref: "main", inputs: {release: $release, note: $note}}')")"
  [ "$status" = 204 ]
}

bake() {
  local weight image stable aborted promoted since image_at weight_at elapsed requests
  weight="$(canary_param "$ENV_NAME" weight)"
  case "$weight" in ''|*[!0-9]*) weight=0 ;; esac
  if [ "$weight" -eq 0 ]; then
    echo "Canary weight is 0: it serves no traffic, so there is nothing to bake."
    return 0
  fi
  image="$(canary_param "$ENV_NAME" image)"
  if ! grep -qE "$RELEASE_RE" <<<"$image"; then
    echo "The canary has not recorded a served release yet."
    return 0
  fi
  if [ "$(canary_image_tag)" != "$image" ] || ! canary_rolled_out; then
    echo "The canary is still rolling to a new release; the bake waits."
    return 0
  fi
  stable="$(stable_tag)"
  if [ "$image" = "$stable" ]; then
    echo "The canary runs the release prod already runs ($image); nothing to promote."
    return 0
  fi
  aborted="$(canary_param "$ENV_NAME" aborted)"
  if [ "$aborted" != "-" ] && [ "$(jq -r '.image // empty' <<<"$aborted" 2>/dev/null)" = "$image" ]; then
    echo "$image was aborted by a canary alarm; it is not proposed."
    return 0
  fi
  promoted="$(canary_param "$ENV_NAME" promoted)"
  if [ "$promoted" = "$image" ]; then
    echo "$image was already proposed for promotion."
    return 0
  fi

  image_at="$(canary_param_changed "$ENV_NAME" image)"
  weight_at="$(canary_param_changed "$ENV_NAME" weight)"
  since=$(( image_at > weight_at ? image_at : weight_at ))
  elapsed=$(( (NOW - since) / 60 ))
  if [ "$elapsed" -lt "$BAKE_MINUTES" ]; then
    echo "Baking $image at ${weight}%: $elapsed of $BAKE_MINUTES minutes."
    summary "- Baking \`$image\` at ${weight}%: $elapsed of $BAKE_MINUTES minutes."
    return 0
  fi
  if ! alarms_clean "$since"; then
    summary "- \`$image\` is not proposed: a canary alarm fired during its bake."
    return 0
  fi
  requests="$(canary_requests "$since")"
  if [ "${requests:-0}" -lt "$MIN_REQUESTS" ]; then
    echo "The canary served $requests requests since the bake started; it needs $MIN_REQUESTS before it is proposed."
    summary "- Waiting for traffic on \`$image\`: $requests of $MIN_REQUESTS requests."
    return 0
  fi
  if ! image_tag_exists "$ECR_FRONTEND_REPOSITORY" "$image"; then
    echo "::warning title=Canary::$image baked cleanly, but $ECR_FRONTEND_REPOSITORY:$image is not in ECR, so it cannot be promoted (prod takes both images of one release)."
    return 0
  fi

  local note="Baked ${elapsed} min on the prod canary at ${weight}% of /api: ${requests} requests, no canary alarm."
  if ! dispatch_promotion "$image" "$note"; then
    echo "::error title=Canary::Could not start Promote dev to prod for $image (needs actions: write)."
    return 1
  fi
  canary_param_set "$ENV_NAME" promoted "$image"
  echo "::notice title=Canary baked::$image: $note Promotion PR requested."
  summary "- \`$image\` baked cleanly ($note) — promotion PR requested."
  aws sns publish --region "$AWS_REGION" \
    --topic-arn "arn:aws:sns:$AWS_REGION:$(aws sts get-caller-identity --query Account --output text):axoview-$ENV_NAME-alerts" \
    --subject "Axoview $ENV_NAME: canary $image ready to promote" \
    --message "$note A promotion PR for $image is being opened; merge it to move the stable pods to this release." >/dev/null 2>&1 || true
}

case "$MODE" in
  follow) follow ;;
  bake) bake ;;
  *) echo "usage: prod-canary.sh follow|bake" >&2; exit 2 ;;
esac
