#!/usr/bin/env bash
# Checks the API canary inputs of Apply infrastructure before the plan
# (docs/breaking-changes.md). Run from envs/<env> after terraform init.
#
#   API_CANARY_IMAGE   backend tag for the canary pod, e.g. master-<40 hex>;
#                      empty keeps (weight > 0) or removes (weight 0) the canary
#   API_CANARY_WEIGHT  0..100, percent of /api the ALB sends to the canary, or
#                      "keep" (the default input): manual mode treats it as 0
#
# Follow-latest mode (the stack has /axoview/<env>/canary/weight, modules/edge/canary_weight.tf):
# the canary follows the newest master build by itself, so api_canary_image
# is refused; the weight is a stored setting, written here (before the plan,
# which reads it) only when a number is given. Raising it from 0 clears the
# record of an aborted release, since raising it is the decision to try again.
#
# Rules:
#   - prod only runs master-<sha> releases, as with promotions
#   - a new image is deployed at weight 0 only, so the canary is healthy in the
#     ALB before it gets any traffic
#   - weight above 0 needs at least one healthy target in the canary group, so
#     the ALB never sends viewers to an empty group
set -euo pipefail

# shellcheck source=../terraform/state-lib.sh
. "$(cd "$(dirname "$0")" && pwd)/../terraform/state-lib.sh"
: "${AWS_REGION:?AWS_REGION is required}"
ENV_NAME="$(basename "$PWD")"
WEIGHT="${API_CANARY_WEIGHT:-keep}"
IMAGE="${API_CANARY_IMAGE:-}"
CANARY_TG='module.environment.module.edge.aws_lb_target_group.api_canary'
PARAM="/axoview/$ENV_NAME/canary"

FOLLOW=false
STORED="$(aws ssm get-parameter --region "$AWS_REGION" --name "$PARAM/weight" \
  --query Parameter.Value --output text 2>/dev/null || true)"
[ -n "$STORED" ] && FOLLOW=true

if [ "$FOLLOW" = true ]; then
  if [ -n "$IMAGE" ]; then
    echo "::error::$ENV_NAME's canary follows the latest master release by itself (follow-latest mode); leave api_canary_image empty."
    exit 1
  fi
  if [ "$WEIGHT" = keep ] || [ -z "$WEIGHT" ]; then
    echo "Canary (follow-latest): keeping the stored weight, ${STORED}%."
    exit 0
  fi
fi
[ "$WEIGHT" = keep ] && WEIGHT=0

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

store_weight() {
  [ "$FOLLOW" = true ] || return 0
  [ "$STORED" = "$WEIGHT" ] && return 0
  aws ssm put-parameter --region "$AWS_REGION" --name "$PARAM/weight" --value "$WEIGHT" \
    --type String --overwrite >/dev/null
  if [ "$WEIGHT" -gt 0 ] && [ "${STORED:-0}" = 0 ]; then
    aws ssm put-parameter --region "$AWS_REGION" --name "$PARAM/aborted" --value "-" \
      --type String --overwrite >/dev/null
  fi
  echo "::notice title=Canary weight::Stored canary weight ${STORED}% -> ${WEIGHT}% (follow-latest); this apply moves the listener."
}

if [ "$WEIGHT" -eq 0 ]; then
  store_weight
  if [ "$FOLLOW" = true ]; then
    echo "Canary (follow-latest): weight 0; all /api traffic goes to the stable pods. The canary keeps following new releases with no traffic."
  else
    echo "Canary: weight 0; all /api traffic goes to the stable pods, and the argocd job removes any canary."
  fi
  exit 0
fi

STATE="$(terraform state list 2>/dev/null || true)"
TG_ARN="$(state_attr "$CANARY_TG" .arn)"
if [ -z "$TG_ARN" ]; then
  echo "::error::There is no canary target group in the $ENV_NAME state yet. Run Apply infrastructure once with api_canary_image set and weight 0, then raise the weight."
  exit 1
fi
HEALTHY="$(aws elbv2 describe-target-health --region "$AWS_REGION" --target-group-arn "$TG_ARN" \
  --query 'length(TargetHealthDescriptions[?TargetHealth.State==`healthy`])' --output text)"
if [ "${HEALTHY:-0}" -lt 1 ]; then
  if [ "$FOLLOW" = true ]; then
    echo "::error::The canary target group $(cut -d/ -f2 <<<"$TG_ARN") has no healthy target, so $WEIGHT% of /api would fail. The follow-latest canary is not running or not healthy yet: check the Prod canary workflow and the axoview-api-canary pod."
  else
    echo "::error::The canary target group $(cut -d/ -f2 <<<"$TG_ARN") has no healthy target, so $WEIGHT% of /api would fail. Deploy a canary (api_canary_image, weight 0) and wait until it is healthy."
  fi
  exit 1
fi
store_weight
echo "::notice title=API canary::$HEALTHY healthy canary target(s); this apply sends $WEIGHT% of /api to the canary."
