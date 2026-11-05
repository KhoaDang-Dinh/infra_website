# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

# --- 2c. API canary (docs/breaking-changes.md) ---------------------------------
# One pod of another API release next to the stable ones, registered in the
# canary target group; the listener's api_canary_weight (Terraform, set by the
# Apply infrastructure input) decides how much /api traffic it gets.
#   API_CANARY_IMAGE set     deploy or replace the canary with that backend tag
#                            (the apply job only allows this at weight 0)
#   unset, weight above 0    keep the canary as it is
#   unset, weight 0          remove the canary
# Follow-latest mode (CANARY_FOLLOW_LATEST=true, prod): the canary always runs.
# Here it keeps the release it serves, or starts on the newest master build;
# the Prod canary workflow (prod-canary.sh) moves it to each new build, and
# its weight is the stored setting Terraform reads (modules/edge/canary_weight.tf), not removed
# at 0.
# Created here from the live stable Deployment, so the canary runs the same pod
# spec, config and ServiceAccount with only the image changed. Not in Git and
# without Argo CD's tracking metadata, so Argo CD neither syncs nor prunes it.
CANARY=axoview-api-canary
CANARY_WEIGHT="${API_CANARY_WEIGHT:-0}"
CANARY_TAG="${API_CANARY_IMAGE:-}"
CANARY_FAILED=false
CANARY_FOLLOW="${CANARY_FOLLOW_LATEST:-false}"
canary_exists() { kubectl -n "$APP_NS" get deployment "$CANARY" >/dev/null 2>&1; }
# shellcheck source=../../release/canary-lib.sh
. "$ROOT/.github/scripts/release/canary-lib.sh"

if [ "$CANARY_FOLLOW" = true ]; then
  CANARY_TAG="$(canary_current_tag)"
  [ -n "$CANARY_TAG" ] || CANARY_TAG="$(newest_master_tag "$ECR_REPOSITORY")"
  if [ -z "$CANARY_TAG" ]; then
    echo "::warning title=Canary::Follow-latest is on, but $ECR_REPOSITORY has no master-<sha> release yet; the canary starts with the first one."
  elif ! stable_api_exists; then
    # A fresh cluster: Argo CD creates the stable API after this step (section
    # 6). The Prod canary workflow creates the canary once the stable API runs.
    echo "::notice title=Canary::The stable API is not deployed yet (new cluster); the Prod canary workflow creates the canary once it runs."
    CANARY_TAG=""
  fi
fi

if [ -n "$CANARY_TAG" ]; then
  [ -n "${API_CANARY_TARGET_GROUP_ARN:-}" ] || { echo "::error::API_CANARY_TARGET_GROUP_ARN is not set: apply Terraform with the canary target group first."; exit 1; }
  stable_api_exists || { echo "::error::No stable axoview-api Deployment to copy the canary from."; exit 1; }
  if ! image_tag_exists "$ECR_REPOSITORY" "$CANARY_TAG"; then
    echo "::error::$ECR_REPOSITORY:$CANARY_TAG is not in ECR. Build it with Push images to ECR in the Axoview repository."
    exit 1
  fi
  if canary_deploy "$CANARY_TAG"; then
    if [ "$CANARY_FOLLOW" = true ]; then
      canary_param_set "$ENV_NAME" image "$CANARY_TAG"
      echo "::notice title=API canary ready::Follow-latest canary serves $CANARY_TAG at the stored weight ($(canary_param "$ENV_NAME" weight)%)."
    else
      echo "::notice title=API canary ready::$CANARY_TAG is healthy in the canary target group with 0% of /api. Raise api_canary_weight in the next Apply infrastructure run."
    fi
  else
    echo "::error::The canary ($CANARY_TAG) did not become healthy in the ALB canary target group within 10 minutes. It gets no traffic at weight 0; the warnings below say why."
    alb_target_diagnostics "$CANARY" "$API_CANARY_TARGET_GROUP_ARN"
    CANARY_FAILED=true
  fi
elif [ "$CANARY_FOLLOW" = true ]; then
  : # no release yet (warned above); never removed in follow-latest mode
elif [ "$CANARY_WEIGHT" -gt 0 ]; then
  if canary_exists; then
    echo "Canary $CANARY kept: $(kubectl -n "$APP_NS" get deployment "$CANARY" -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}') takes $CANARY_WEIGHT% of /api."
  else
    echo "::error::api_canary_weight is $CANARY_WEIGHT but there is no canary Deployment. Run with api_canary_image and weight 0 first."
    CANARY_FAILED=true
  fi
elif canary_exists || kubectl -n "$APP_NS" get targetgroupbinding "$CANARY" >/dev/null 2>&1; then
  # Weight 0 is already applied (the apply job runs first), so nothing is sent
  # to the canary. Deleting the binding deregisters its pod from the ALB.
  kubectl -n "$APP_NS" delete targetgroupbinding "$CANARY" --ignore-not-found --wait=true
  kubectl -n "$APP_NS" delete deployment "$CANARY" --ignore-not-found
  kubectl -n "$APP_NS" delete service "$CANARY" --ignore-not-found
  echo "::notice title=API canary removed::All /api traffic goes to the stable axoview-api pods."
fi
