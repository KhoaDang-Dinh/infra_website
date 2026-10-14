#!/usr/bin/env bash
# Second half of an environment destroy: delete the stack's IAM roles with the
# EC2 runner's instance profile, then drop them from the Terraform state.
#
#   delete-env-roles.sh dev|prod      (run from envs/<env>, after terraform init)
#
# The OIDC Terraform role has already destroyed everything else, including the
# roles' policy attachments and inline policies. Role deletion is kept on the
# runner role so the Terraform roles never need to delete IAM roles during a
# teardown. Only roles named axoview-<env>-* that this state tracks are touched.
#
# The runner role needs, on arn:aws:iam::<account>:role/axoview-<env>-*:
#   iam:GetRole, iam:ListInstanceProfilesForRole, iam:ListAttachedRolePolicies,
#   iam:ListRolePolicies, iam:DetachRolePolicy, iam:DeleteRolePolicy, iam:DeleteRole
# and iam:RemoveRoleFromInstanceProfile on instance-profile/eks-* (EKS node groups).
set -euo pipefail

ENV="${1:-}"
case "$ENV" in
  dev|prod) ;;
  *) echo "::error::Usage: $0 dev|prod"; exit 1 ;;
esac
PREFIX="axoview-$ENV-"

# Role addresses and names from the state (read with the OIDC credentials).
STATE_JSON="$(terraform show -json)"
mapfile -t ROWS < <(jq -r '
  [.. | objects
   | select(.mode? == "managed" and .type? == "aws_iam_role" and .address? != null)
   | "\(.address)\t\(.values.name)"] | unique[]' <<<"$STATE_JSON")

if [ "${#ROWS[@]}" -eq 0 ]; then
  echo "No IAM roles left in the $ENV state."
  exit 0
fi

ADDRESSES=()
NAMES=()
for row in "${ROWS[@]}"; do
  addr="${row%%$'\t'*}"; name="${row#*$'\t'}"
  case "$name" in
    "$PREFIX"*) ;;
    *) echo "::error::$addr is named '$name', not $PREFIX*; refusing to delete it with the runner role."; exit 1 ;;
  esac
  ADDRESSES+=("$addr"); NAMES+=("$name")
done

# Every AWS call below uses the instance profile: drop the OIDC session that
# configure-aws-credentials exported for this job.
runner() {
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN -u AWS_PROFILE \
      -u AWS_ROLE_ARN -u AWS_WEB_IDENTITY_TOKEN_FILE aws "$@"
}

CALLER="$(runner sts get-caller-identity --query Arn --output text)"
case "$CALLER" in
  *:assumed-role/axoview-github-*)
    echo "::error::Expected the EC2 instance profile, got $CALLER."; exit 1 ;;
esac
echo "Deleting ${#NAMES[@]} $ENV IAM role(s) as $CALLER."

fail() {
  echo "::error::$1"
  echo "::error::The EC2 runner role needs the DeleteEnvironmentRoles statement of the runner bootstrap policy (IAM actions on role/$PREFIX*)."
  exit 1
}

# list <aws iam args...>: one value per line, nothing for an empty list; fails
# (with the AWS error on stderr) when the call fails.
list() {
  local out
  out="$(runner iam "$@" --output text)" || return 1
  tr '\t' '\n' <<<"$out" | grep -v -e '^None$' -e '^$' || true
}

for name in "${NAMES[@]}"; do
  if ! err="$(runner iam get-role --role-name "$name" 2>&1 >/dev/null)"; then
    if grep -q NoSuchEntity <<<"$err"; then
      echo "Role $name: already deleted."
      continue
    fi
    fail "Cannot read role $name: $err"
  fi

  PROFILES="$(list list-instance-profiles-for-role --role-name "$name" \
    --query 'InstanceProfiles[].InstanceProfileName')" || fail "Cannot list instance profiles of $name."
  ATTACHED="$(list list-attached-role-policies --role-name "$name" \
    --query 'AttachedPolicies[].PolicyArn')" || fail "Cannot list attached policies of $name."
  INLINE="$(list list-role-policies --role-name "$name" \
    --query 'PolicyNames[]')" || fail "Cannot list inline policies of $name."

  for profile in $PROFILES; do
    runner iam remove-role-from-instance-profile --role-name "$name" \
      --instance-profile-name "$profile" || fail "Cannot remove $name from instance profile $profile."
    echo "Role $name: removed from instance profile $profile."
  done
  for arn in $ATTACHED; do
    runner iam detach-role-policy --role-name "$name" --policy-arn "$arn" \
      || fail "Cannot detach $arn from $name."
    echo "Role $name: detached $arn."
  done
  for policy in $INLINE; do
    runner iam delete-role-policy --role-name "$name" --policy-name "$policy" \
      || fail "Cannot delete inline policy $policy from $name."
    echo "Role $name: deleted inline policy $policy."
  done
  runner iam delete-role --role-name "$name" || fail "Cannot delete role $name."
  echo "Role $name: deleted."
done

# The roles are gone in AWS; remove them from the state (OIDC credentials again).
terraform state rm "${ADDRESSES[@]}"
