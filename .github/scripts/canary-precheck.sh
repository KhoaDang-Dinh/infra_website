#!/usr/bin/env bash
# Checks the API canary inputs of Apply infrastructure before the plan
# (docs/breaking-changes.md). Run from envs/<env> after terraform init.
#
#   API_CANARY_IMAGE   backend tag for the canary pod, e.g. master-<40 hex>;
#                      empty keeps (weight > 0) or removes (weight 0) the canary
#   API_CANARY_WEIGHT  0..100, percent of /api the ALB sends to the canary
#
# Rules:
#   - prod only runs master-<sha> releases, as with promotions
#   - a new image is deployed at weight 0 only, so the canary is healthy in the
#     ALB before it gets any traffic
#   - weight above 0 needs at least one healthy target in the canary group, so
#     the ALB never sends viewers to an empty group
set -euo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
ENV_NAME="$(basename "$PWD")"
WEIGHT="${API_CANARY_WEIGHT:-0}"
IMAGE="${API_CANARY_IMAGE:-}"
CANARY_TG='module.environment.aws_lb_target_group.api_canary'

case "$WEIGHT" in
  ''|*[!0-9]*) echo "::error::api_canary_weight must be a whole number from 0 to 100. Got: $WEIGHT"; exit 1 ;;
esac
if [ "$WEIGHT" -gt 100 ]; then
  echo "::error::api_canary_weight must be at most 100. Got: $WEIGHT"
  exit 1
fi

if [ -n "$IMAGE" ]; then
  case "$ENV_NAME" in
    prod) pattern='^master-[0-9a-f]{40}$' ;;
    *) pattern='^(dev|master)-[0-9a-f]{40}$' ;;
  esac
  if ! grep -qE "$pattern" <<<"$IMAGE"; then
    echo "::error::api_canary_image '$IMAGE' is not a release tag $ENV_NAME can run ($pattern). Use the tag Push images to ECR printed, e.g. master-<full commit sha>."
    exit 1
  fi
  if [ "$WEIGHT" -gt 0 ]; then
    echo "::error::Deploy a new canary image at api_canary_weight 0, then raise the weight in a later run once it is healthy. Got image $IMAGE with weight $WEIGHT."
    exit 1
  fi
  echo "Canary: deploying $IMAGE at weight 0 (no traffic until a later run raises it)."
  exit 0
fi

if [ "$WEIGHT" -eq 0 ]; then
  echo "Canary: weight 0; all /api traffic goes to the stable pods, and the argocd job removes any canary."
  exit 0
fi

TG_ARN="$(terraform show -json | jq -r --arg a "$CANARY_TG" \
  '[.values.root_module.child_modules[]?.resources[]? | select(.address == $a) | .values.arn][0] // empty')"
if [ -z "$TG_ARN" ]; then
  echo "::error::There is no canary target group in the $ENV_NAME state yet. Run Apply infrastructure once with api_canary_image set and weight 0, then raise the weight."
  exit 1
fi
HEALTHY="$(aws elbv2 describe-target-health --region "$AWS_REGION" --target-group-arn "$TG_ARN" \
  --query 'length(TargetHealthDescriptions[?TargetHealth.State==`healthy`])' --output text)"
if [ "${HEALTHY:-0}" -lt 1 ]; then
  echo "::error::The canary target group $(cut -d/ -f2 <<<"$TG_ARN") has no healthy target, so $WEIGHT% of /api would fail. Deploy a canary (api_canary_image, weight 0) and wait until it is healthy."
  exit 1
fi
echo "::notice title=API canary::$HEALTHY healthy canary target(s); this apply sends $WEIGHT% of /api to the canary."
