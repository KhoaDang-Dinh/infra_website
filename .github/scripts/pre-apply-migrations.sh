#!/usr/bin/env bash
# One-time ordering fixes Terraform cannot express, run from an environment
# stack directory (envs/dev, envs/prod) after `terraform init` and before
# `terraform plan`, with the same variables. Each step checks the state first,
# so on an up-to-date environment this does nothing.
#
#   ALB pod target group (edge.tf): the listener moved from the node target
#   group (aws_lb_target_group.api, removed) to the pod target group
#   (api_pods). Terraform does not order "update the listener" before "delete
#   the old group", so an apply tries the delete first and fails with
#   "ResourceInUse: Target group ... is currently in use by a listener". A
#   targeted apply of the listener does not help either: it pulls in the old
#   group, which the listener depended on, and fails the same way.
#   While the old group is still in state, this:
#     1. creates the pod target group if it does not exist yet (targeted
#        apply of that group alone; it depends only on the VPC),
#     2. points the listener at it with the AWS CLI (modify-listener),
#   so the plan finds the listener as configured and only deletes the old,
#   now unused group.
set -euo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
HERE="$(cd "$(dirname "$0")" && pwd)"
OLD_TG='module.environment.aws_lb_target_group.api'
NEW_TG='module.environment.aws_lb_target_group.api_pods'
LISTENER='module.environment.aws_lb_listener.https'

STATE="$(terraform state list 2>/dev/null || true)"
if ! grep -qxF "$OLD_TG" <<<"$STATE"; then
  echo "No pending migrations."
  exit 0
fi

attr() {   # attr <address> <attribute>: from the current state
  terraform show -json | jq -r --arg a "$1" --arg k "$2" \
    '[.values.root_module.child_modules[]?.resources[]? | select(.address == $a) | .values[$k]][0] // empty'
}

if ! grep -qxF "$NEW_TG" <<<"$STATE"; then
  echo "Creating the pod target group first."
  # TF_CLI_ARGS_plan holds -var-file=<tfvars> when one is configured
  # (terraform-config action); this apply needs the same variables.
  # shellcheck disable=SC2086
  "$HERE/terraform-run.sh" apply -auto-approve ${TF_CLI_ARGS_plan:-} -target="$NEW_TG"
fi

LISTENER_ARN="$(attr "$LISTENER" arn)"
NEW_TG_ARN="$(attr "$NEW_TG" arn)"
if [ -z "$LISTENER_ARN" ] || [ -z "$NEW_TG_ARN" ]; then
  echo "::error::Could not read the listener or the pod target group ARN from the state (listener '$LISTENER_ARN', target group '$NEW_TG_ARN')."
  exit 1
fi

CURRENT="$(aws elbv2 describe-listeners --region "$AWS_REGION" --listener-arns "$LISTENER_ARN" \
  --query 'Listeners[0].DefaultActions[0].[TargetGroupArn, ForwardConfig.TargetGroups[0].TargetGroupArn]' \
  --output text | tr '\t' '\n' | grep -v '^None$' | head -1)"
if [ "$CURRENT" = "$NEW_TG_ARN" ]; then
  echo "The listener already forwards to the pod target group."
else
  echo "Pointing the listener at the pod target group (was ${CURRENT:-none})."
  aws elbv2 modify-listener --region "$AWS_REGION" --listener-arn "$LISTENER_ARN" \
    --default-actions "Type=forward,TargetGroupArn=$NEW_TG_ARN" >/dev/null
fi
echo "::notice title=ALB listener moved::The listener forwards to the pod target group; this run's plan deletes the old node target group."
