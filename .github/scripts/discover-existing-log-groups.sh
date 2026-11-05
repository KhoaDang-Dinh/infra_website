#!/usr/bin/env bash
# Run in envs/dev or envs/prod after Terraform init + AWS credentials, before
# plan. The EKS CloudWatch add-on may already have created these log groups,
# and skip_destroy preserves them when Terraform destroys a cluster.
#
# Discovery must be exact; describe-log-groups uses prefix matching.
# Never swallow AWS errors: a missed import causes ResourceAlreadyExistsException.
set -euo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
: "${GITHUB_ENV:?GITHUB_ENV is required (GitHub Actions)}"

env_name="$(basename "$PWD")"
case "$env_name" in
  dev|prod) ;;
  *) echo "::error::Run log-group discovery inside envs/dev or envs/prod."; exit 1 ;;
esac

prefix="/aws/containerinsights/axoview-$env_name/"
groups=()

for group in application dataplane host performance; do
  name="$prefix$group"
  # Server-side prefix filtering is not an existence check. The exact-name
  # JMESPath condition avoids accidentally adopting a similarly named group.
  if ! actual="$(aws logs describe-log-groups \
      --region "$AWS_REGION" \
      --log-group-name-prefix "$name" \
      --query "logGroups[?logGroupName=='$name'].logGroupName | [0]" \
      --output text)"; then
    echo "::error::Could not inspect CloudWatch log group $name. Fix AWS IAM or region; refusing an unsafe plan."
    exit 1
  fi
  if [[ "$actual" == "$name" ]]; then
    groups+=("$group")
    echo "CloudWatch log group already exists: $name (adopt via Terraform import block)"
  elif [[ -z "$actual" || "$actual" == "None" ]]; then
    echo "CloudWatch log group absent: $name (Terraform will create)"
  else
    echo "::error::Unexpected DescribeLogGroups result for $name: $actual"
    exit 1
  fi
done

value="$(jq -cn '$ARGS.positional' --args "${groups[@]}")"
echo "TF_VAR_existing_container_insights_log_groups=$value" >> "$GITHUB_ENV"
echo "Existing log groups for Terraform import: $value"
