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
#     1. adopts the pod target group if an earlier failed apply created it
#        outside state (terraform import), or creates it if it does not exist
#        (targeted apply of that group alone; it depends only on the VPC),
#     2. points the listener at it with the AWS CLI (modify-listener),
#   so the plan finds the listener as configured and only deletes the old,
#   now unused group.
#
#   Container Insights log groups (logging.tf): created by the CloudWatch
#   add-on before Terraform managed them, and kept when a cluster is destroyed.
#   Imported when they exist so Terraform can set their retention.
#
#   Resources an interrupted apply left outside state: the first applies of
#   the pod target group change created some of its resources (the ALB to pods
#   rule, the controller's IAM role and policy and Pod Identity association,
#   two SSM parameters) without recording them, so the next apply fails with
#   "already exists". Each one missing from state is imported when it exists
#   in AWS; when it does not, the import fails harmlessly and the apply
#   creates it.
set -euo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ENV_NAME="$(basename "$PWD")"   # envs/dev, envs/prod
NAME="axoview-$ENV_NAME"        # local.name in modules/environment
OLD_TG='module.environment.aws_lb_target_group.api'
NEW_TG='module.environment.aws_lb_target_group.api_pods'
LISTENER='module.environment.aws_lb_listener.https'

STATE="$(terraform state list 2>/dev/null || true)"

attr() {   # attr <address> <jq path under .values>: from the current state
  terraform show -json | jq -r --arg a "$1" \
    "[.values.root_module.child_modules[]?.resources[]? | select(.address == \$a) | .values$2][0] // empty"
}

# adopt <address> <import id>: import when missing from state and present in AWS.
adopt() {
  grep -qxF "$1" <<<"$STATE" && return 0
  [ -n "$2" ] || return 0
  local out
  # TF_CLI_ARGS_plan holds -var-file=<tfvars> when one is configured
  # (terraform-config action); import needs the same variables as plan.
  # shellcheck disable=SC2086
  if out="$(terraform import -input=false -no-color ${TF_CLI_ARGS_plan:-} "$1" "$2" 2>&1)"; then
    echo "Adopted $1 ($2) into state."
  elif grep -qiE 'non-existent|not found|NoSuchEntity|does not exist|Cannot import' <<<"$out"; then
    echo "$1: not in AWS either; the apply creates it."
  else
    echo "::warning::Could not import $1 ($2): $(grep -m1 'Error' <<<"$out" | cut -c1-300)"
  fi
}

if grep -qxF 'module.environment.aws_eks_cluster.this' <<<"$STATE"; then
  CLUSTER_SG="$(attr module.environment.aws_eks_cluster.this '.vpc_config[0].cluster_security_group_id')"
  ALB_SG="$(attr module.environment.aws_security_group.alb '.id')"
  if [ -n "$CLUSTER_SG" ] && [ -n "$ALB_SG" ]; then
    adopt 'module.environment.aws_security_group_rule.pods_from_alb' "${CLUSTER_SG}_ingress_tcp_3001_3001_${ALB_SG}"
  fi
  adopt 'module.environment.aws_iam_role.lb_controller' "$NAME-lb-controller"
  adopt 'module.environment.aws_iam_role_policy.lb_controller' "$NAME-lb-controller:$NAME-lb-controller-targets"
  ASSOC="$(aws eks list-pod-identity-associations --region "$AWS_REGION" --cluster-name "$NAME" \
    --namespace kube-system --service-account aws-load-balancer-controller \
    --query 'associations[0].associationId' --output text 2>/dev/null || true)"
  if [ -n "$ASSOC" ] && [ "$ASSOC" != "None" ]; then
    adopt 'module.environment.aws_eks_pod_identity_association.lb_controller' "$NAME,$ASSOC"
  fi
  adopt 'module.environment.aws_ssm_parameter.deployment["api_target_group_arn"]' "/axoview/$ENV_NAME/deployment/api_target_group_arn"
  adopt 'module.environment.aws_ssm_parameter.deployment["vpc_id"]' "/axoview/$ENV_NAME/deployment/vpc_id"
  STATE="$(terraform state list 2>/dev/null || true)"
fi

# Container Insights log groups (logging.tf): the add-on used to create them
# outside Terraform, and they outlive a destroyed cluster, so adopt the ones
# that exist; the apply creates the rest (with retention) before the add-on.
for group in application dataplane host performance; do
  adopt "module.environment.aws_cloudwatch_log_group.container_insights[\"$group\"]" "/aws/containerinsights/$NAME/$group"
done

if ! grep -qxF "$OLD_TG" <<<"$STATE"; then
  echo "No pending listener migration."
  exit 0
fi

if ! grep -qxF "$NEW_TG" <<<"$STATE"; then
  # An earlier failed apply may have created it without recording it in state.
  # Its name is substr("axoview-<env>-api-pods", 0, 32); <env> is this stack's
  # directory (envs/dev, envs/prod).
  NEW_TG_NAME="$NAME-api-pods"
  EXISTING="$(aws elbv2 describe-target-groups --region "$AWS_REGION" --names "$NEW_TG_NAME" \
    --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
  # TF_CLI_ARGS_plan holds -var-file=<tfvars> when one is configured
  # (terraform-config action); import and apply need the same variables.
  if [ -n "$EXISTING" ] && [ "$EXISTING" != "None" ]; then
    echo "Adopting the existing pod target group $NEW_TG_NAME into state."
    # shellcheck disable=SC2086
    terraform import -input=false -no-color ${TF_CLI_ARGS_plan:-} "$NEW_TG" "$EXISTING"
  else
    echo "Creating the pod target group first."
    # shellcheck disable=SC2086
    "$HERE/terraform-run.sh" apply -auto-approve ${TF_CLI_ARGS_plan:-} -target="$NEW_TG"
  fi
fi

LISTENER_ARN="$(attr "$LISTENER" .arn)"
NEW_TG_ARN="$(attr "$NEW_TG" .arn)"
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
