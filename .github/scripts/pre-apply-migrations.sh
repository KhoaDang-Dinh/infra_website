#!/usr/bin/env bash
# One-time ordering fixes Terraform cannot express, run from an environment
# stack directory (envs/dev, envs/prod) after `terraform init` and before
# `terraform plan`, with the same variables. Each step checks the state first,
# so on an up-to-date environment this does nothing.
#
#   ALB pod target group (edge.tf): the listener moved from the node target
#   group (aws_lb_target_group.api, removed) to the pod target group
#   (api_pods). Terraform does not order "update the listener" before "delete
#   the old group", so a single apply can try the delete first and fail with
#   "ResourceInUse: Target group ... is currently in use by a listener". While
#   the old group is still in state, this applies the new group and the
#   listener first (targeted); the normal plan then deletes the old group.
set -euo pipefail

STATE="$(terraform state list 2>/dev/null || true)"

if grep -qxF 'module.environment.aws_lb_target_group.api' <<<"$STATE"; then
  echo "Moving the ALB listener to the pod target group before the old node target group is deleted."
  # TF_CLI_ARGS_plan holds -var-file=<tfvars> when one is configured
  # (terraform-config action); this apply needs the same variables.
  # shellcheck disable=SC2086
  terraform apply -input=false -no-color -auto-approve ${TF_CLI_ARGS_plan:-} \
    -target=module.environment.aws_lb_target_group.api_pods \
    -target=module.environment.aws_security_group.alb \
    -target=module.environment.aws_security_group_rule.pods_from_alb \
    -target=module.environment.aws_lb_listener.https
  echo "::notice title=ALB listener moved::The listener now forwards to the pod target group; this run's plan deletes the old node target group."
else
  echo "No pending migrations."
fi
