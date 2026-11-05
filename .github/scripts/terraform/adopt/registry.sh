# shellcheck shell=bash
# Sourced by adopt-existing.sh. For each resource type adopt/candidates.jq
# lists: how to find one that already exists in AWS, its Terraform import ID,
# and whether reusing it keeps the deployment as Terraform defines it.
#
# check_candidate <candidate JSON> prints one line:
#   absent                  nothing in AWS: the apply creates it
#   adopt<TAB><import id>   reuse it: Terraform imports it and then manages
#                           every setting it defines (update in place)
#   unsafe<TAB><reason>     it exists, but reusing it would keep something
#                           Terraform does not manage (see delete_candidate)
# and returns non-zero when AWS cannot be asked (fail closed: an unanswered
# lookup is never taken for "absent").
#
# Why most types are safe to reuse: after the import, the plan updates the
# resource to its configuration, and plan-guard.sh stops any replacement of
# protected (data or traffic carrying) types. The exceptions are resources
# whose extra pieces live outside the resource itself: an IAM role keeps
# policies attached by someone else, a bucket of another account cannot be
# managed at all.

: "${AWS_REGION:?AWS_REGION is required}"

# lookup <not-found regex> <aws args...>: stdout of the call; returns
# 0 found, 1 absent (the error matched), 2 any other error. A regex of -
# means the call has no not-found error (list calls).
lookup() {
  local notfound="$1" out err rc
  shift
  err="$(mktemp)"
  out="$(aws --region "$AWS_REGION" "$@" 2>"$err")" && rc=0 || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s' "$out"
    rm -f "$err"
    return 0
  fi
  if [ "$notfound" != - ] && grep -qE "$notfound" "$err"; then
    rm -f "$err"
    return 1
  fi
  echo "::error::aws $*: $(tr '\n' ' ' <"$err" | cut -c1-400)" >&2
  rm -f "$err"
  return 2
}

# found_or <id> <lookup...>: adopt <id> when the lookup finds it.
found_or() {
  local id="$1" rc=0
  shift
  lookup "$@" >/dev/null || rc=$?
  case "$rc" in
    0) printf 'adopt\t%s\n' "$id" ;;
    1) echo absent ;;
    *) return 1 ;;
  esac
}

account_id() {
  [ -n "${ACCOUNT_ID:-}" ] || ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
  printf '%s' "$ACCOUNT_ID"
}

f() { jq -r --arg k "$1" '.[$k] | tostring' <<<"$C"; }

check_candidate() {
  local C="$1" type out rc=0
  type="$(f type)"
  case "$type" in
    aws_cloudwatch_log_group)
      # describe-log-groups matches by prefix; only the exact name counts.
      out="$(lookup - logs describe-log-groups --log-group-name-prefix "$(f name)" \
        --query "logGroups[?logGroupName=='$(f name)'].logGroupName | [0]" --output text)" || return 1
      if [ "$out" = "$(f name)" ]; then printf 'adopt\t%s\n' "$(f name)"; else echo absent; fi
      ;;
    aws_ssm_parameter)
      found_or "$(f name)" 'ParameterNotFound' ssm get-parameter --name "$(f name)" ;;
    aws_iam_role)
      check_iam_role ;;
    aws_iam_role_policy)
      found_or "$(f role):$(f name)" 'NoSuchEntity' iam get-role-policy --role-name "$(f role)" --policy-name "$(f name)" ;;
    aws_iam_role_policy_attachment)
      out="$(lookup 'NoSuchEntity' iam list-attached-role-policies --role-name "$(f role)" \
        --query 'AttachedPolicies[].PolicyArn' --output json)" || rc=$?
      case "$rc" in
        0) if jq -e --arg a "$(f policy_arn)" 'index($a) != null' <<<"$out" >/dev/null; then
             printf 'adopt\t%s/%s\n' "$(f role)" "$(f policy_arn)"
           else echo absent; fi ;;
        1) echo absent ;;
        *) return 1 ;;
      esac
      ;;
    aws_eks_pod_identity_association)
      out="$(lookup 'ResourceNotFoundException' eks list-pod-identity-associations --cluster-name "$(f cluster_name)" \
        --namespace "$(f namespace)" --service-account "$(f service_account)" \
        --query 'associations[0].associationId' --output text)" || rc=$?
      case "$rc" in
        0) if [ -n "$out" ] && [ "$out" != None ]; then printf 'adopt\t%s,%s\n' "$(f cluster_name)" "$out"; else echo absent; fi ;;
        1) echo absent ;;
        *) return 1 ;;
      esac
      ;;
    aws_eks_addon)
      found_or "$(f cluster_name):$(f addon_name)" 'ResourceNotFoundException' eks describe-addon \
        --cluster-name "$(f cluster_name)" --addon-name "$(f addon_name)" ;;
    aws_eks_access_entry)
      found_or "$(f cluster_name):$(f principal_arn)" 'ResourceNotFoundException' eks describe-access-entry \
        --cluster-name "$(f cluster_name)" --principal-arn "$(f principal_arn)" ;;
    aws_eks_cluster)
      found_or "$(f name)" 'ResourceNotFoundException' eks describe-cluster --name "$(f name)" ;;
    aws_cognito_identity_provider)
      found_or "$(f user_pool_id):$(f provider_name)" 'ResourceNotFoundException' cognito-idp describe-identity-provider \
        --user-pool-id "$(f user_pool_id)" --provider-name "$(f provider_name)" ;;
    aws_security_group_rule)
      check_sg_rule ;;
    aws_s3_bucket)
      check_s3_bucket ;;
    aws_dynamodb_table)
      found_or "$(f name)" 'ResourceNotFoundException' dynamodb describe-table --table-name "$(f name)" ;;
    aws_lambda_function)
      found_or "$(f function_name)" 'ResourceNotFoundException' lambda get-function --function-name "$(f function_name)" ;;
    aws_glue_catalog_database)
      found_or "$(account_id):$(f name)" 'EntityNotFoundException' glue get-database --name "$(f name)" ;;
    aws_athena_workgroup)
      found_or "$(f name)" 'is not found' athena get-work-group --work-group "$(f name)" ;;
    aws_budgets_budget)
      found_or "$(account_id):$(f name)" 'NotFoundException' budgets describe-budget \
        --account-id "$(account_id)" --budget-name "$(f name)" ;;
    aws_cloudfront_function)
      found_or "$(f name)" 'NoSuchFunctionExists' cloudfront describe-function --name "$(f name)" ;;
    aws_lb)
      out="$(lookup 'LoadBalancerNotFound' elbv2 describe-load-balancers --names "$(f name)" \
        --query 'LoadBalancers[0].LoadBalancerArn' --output text)" || rc=$?
      case "$rc" in 0) printf 'adopt\t%s\n' "$out" ;; 1) echo absent ;; *) return 1 ;; esac
      ;;
    aws_lb_target_group)
      out="$(lookup 'TargetGroupNotFound' elbv2 describe-target-groups --names "$(f name)" \
        --query 'TargetGroups[0].TargetGroupArn' --output text)" || rc=$?
      case "$rc" in 0) printf 'adopt\t%s\n' "$out" ;; 1) echo absent ;; *) return 1 ;; esac
      ;;
    *)
      echo "::error::adopt/registry.sh has no check for $type" >&2
      return 1
      ;;
  esac
}

# An IAM role is reused only when it carries nothing Terraform would not put
# there itself: its inline policies and attached managed policies must all be
# ones this plan defines for it. Anything else would stay on the role, as
# extra access no configuration shows.
check_iam_role() {
  local role inline attached extra rc=0
  role="$(f name)"
  lookup 'NoSuchEntity' iam get-role --role-name "$role" >/dev/null || rc=$?
  case "$rc" in 0) ;; 1) echo absent; return 0 ;; *) return 1 ;; esac
  inline="$(lookup - iam list-role-policies --role-name "$role" --query 'PolicyNames' --output json)" || return 1
  attached="$(lookup - iam list-attached-role-policies --role-name "$role" \
    --query 'AttachedPolicies[].PolicyArn' --output json)" || return 1
  extra="$(jq -rn --argjson c "$C" --argjson inline "$inline" --argjson attached "$attached" '
    [ ($inline - $c.expected_inline)[] | "inline policy \(.)" ]
    + [ ($attached - $c.expected_attached)[] | "attached policy \(.)" ] | join(", ")')"
  if [ -n "$extra" ]; then
    printf 'unsafe\tIAM role %s has policies Terraform does not define for it: %s\n' "$role" "$extra"
  else
    printf 'adopt\t%s\n' "$role"
  fi
}

# Only the form this stack uses: a rule whose source is another security group.
# Import ID: <sg>_<type>_<protocol>_<from>_<to>_<source sg>.
check_sg_rule() {
  local out
  out="$(lookup - ec2 describe-security-group-rules \
    --filters "Name=group-id,Values=$(f security_group_id)" --output json)" || return 1
  if jq -e --argjson c "$C" '
      [ .SecurityGroupRules[]
        | select((.IsEgress == ($c.type == "egress"))
                 and .IpProtocol == $c.protocol
                 and .FromPort == ($c.from_port | tonumber) and .ToPort == ($c.to_port | tonumber)
                 and .ReferencedGroupInfo.GroupId == $c.source_security_group_id) ] | length > 0' <<<"$out" >/dev/null; then
    printf 'adopt\t%s_%s_%s_%s_%s_%s\n' "$(f security_group_id)" "$(f type)" "$(f protocol)" \
      "$(f from_port)" "$(f to_port)" "$(f source_security_group_id)"
  else
    echo absent
  fi
}

# A bucket name is global: 404 means free, 403 means another account owns it,
# which Terraform can neither adopt nor create.
check_s3_bucket() {
  local err rc=0
  err="$(aws --region "$AWS_REGION" s3api head-bucket --bucket "$(f bucket)" 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'adopt\t%s\n' "$(f bucket)"
  elif grep -qE '\(404\)|Not Found|NoSuchBucket' <<<"$err"; then
    echo absent
  elif grep -qE '\(403\)|Forbidden' <<<"$err"; then
    printf 'unsafe\tbucket %s exists in another AWS account (or denies this one); choose another name\n' "$(f bucket)"
  else
    echo "::error::aws s3api head-bucket $(f bucket): $(tr '\n' ' ' <<<"$err" | cut -c1-400)" >&2
    return 1
  fi
}

# delete_candidate <candidate JSON>: remove an unsafe resource so the apply
# creates it as configured (existing_resources=replace-unsafe). Returns
# non-zero for a type that cannot be deleted this way.
delete_candidate() {
  local C="$1" role p
  case "$(f type)" in
    aws_iam_role)
      role="$(f name)"
      for p in $(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text); do
        aws iam detach-role-policy --role-name "$role" --policy-arn "$p"
      done
      for p in $(aws iam list-role-policies --role-name "$role" --query 'PolicyNames' --output text); do
        aws iam delete-role-policy --role-name "$role" --policy-name "$p"
      done
      for p in $(aws iam list-instance-profiles-for-role --role-name "$role" --query 'InstanceProfiles[].InstanceProfileName' --output text); do
        aws iam remove-role-from-instance-profile --role-name "$role" --instance-profile-name "$p"
      done
      aws iam delete-role --role-name "$role"
      ;;
    *)
      return 1
      ;;
  esac
}
