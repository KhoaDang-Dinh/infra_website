# Reads `terraform show -json <plan>`; prints one JSON object per resource the
# plan would create whose type is in the registry (adopt/registry.sh) and whose
# identifying fields are already known, e.g.
#   {"address":"module.environment.module.cluster.aws_cloudwatch_log_group.container_insights[\"host\"]",
#    "type":"aws_cloudwatch_log_group","name":"/aws/containerinsights/axoview-dev/host"}
# A resource whose name is not known yet depends on something that does not
# exist either, so it cannot collide with anything in AWS.

# Identifying fields per type: what registry.sh needs to find the resource and
# build its import ID.
def fields: {
  aws_athena_workgroup:             ["name"],
  aws_budgets_budget:               ["name"],
  aws_cloudfront_function:          ["name"],
  aws_cloudwatch_log_group:         ["name"],
  aws_cognito_identity_provider:    ["user_pool_id", "provider_name"],
  aws_dynamodb_table:               ["name"],
  aws_eks_access_entry:             ["cluster_name", "principal_arn"],
  aws_eks_addon:                    ["cluster_name", "addon_name"],
  aws_eks_cluster:                  ["name"],
  aws_eks_pod_identity_association: ["cluster_name", "namespace", "service_account"],
  aws_glue_catalog_database:        ["name"],
  aws_iam_role:                     ["name"],
  aws_iam_role_policy:              ["role", "name"],
  aws_iam_role_policy_attachment:   ["role", "policy_arn"],
  aws_lambda_function:              ["function_name"],
  aws_lb:                           ["name"],
  aws_lb_target_group:              ["name"],
  aws_s3_bucket:                    ["bucket"],
  aws_security_group_rule:          ["security_group_id", "type", "protocol", "from_port", "to_port", "source_security_group_id"],
  aws_ssm_parameter:                ["name"]
};

. as $plan
| [ $plan.resource_changes[]? | select(.mode == "managed") ] as $changes

# The module config block of a resource change (configuration.root_module,
# then module_calls.<name>.module per module in its address).
| def config_of($rc):
    ([ ($rc.module_address // "") | scan("module\\.([A-Za-z0-9_-]+)(?:\\[[^\\]]*\\])?") | .[0] ]) as $path
    | (reduce $path[] as $m ($plan.configuration.root_module; .module_calls[$m].module)) as $mod
    | ($rc.address | sub("^.*?(?<r>[A-Za-z0-9_]+\\.[A-Za-z0-9_]+)(\\[[^\\]]*\\])?$"; "\(.r)")) as $local
    | [ $mod.resources[]? | select(.address == $local) ][0];

  # A value from the plan, or null when unknown at plan time.
  def known($rc; $f):
    if (($rc.change.after_unknown // {})[$f] == true) then null else $rc.change.after[$f] end;

  # The role of an IAM policy or attachment. When the role is still to be
  # created its name is unknown in the policy, so follow the configuration:
  # role = aws_iam_role.<x>.id -> the planned name of that role.
  def role_of($rc):
    known($rc; "role") // (
      [ config_of($rc).expressions.role.references[]? | select(test("^aws_iam_role\\.[A-Za-z0-9_]+(\\[[0-9]+\\])?$")) ]
      | max_by(length) // null
      | if . == null then null else
          ((($rc.module_address // "") | if . == "" then "" else . + "." end) + .) as $role_addr
          | [ $changes[] | select(.address == $role_addr) | known(.; "name") ][0]
        end
    );

  def value($rc; $f): if $f == "role" and ($rc.type | test("^aws_iam_role_policy")) then role_of($rc) else known($rc; $f) end;

  # What Terraform will attach to each role: an adopted role may carry nothing else.
  ([ $changes[] | select(.change.actions != ["delete"] and .type == "aws_iam_role_policy")
     | {role: role_of(.), name: .change.after.name} ]) as $inline
  | ([ $changes[] | select(.change.actions != ["delete"] and .type == "aws_iam_role_policy_attachment")
     | {role: role_of(.), arn: .change.after.policy_arn} ]) as $attached

  | $changes[]
  | select(.change.actions == ["create"] and (.change.importing == null))
  | . as $rc
  | (fields[$rc.type] // empty) as $f
  | ([ $f[] | {key: ., value: value($rc; .)} ] | from_entries) as $vals
  | select([ $vals[] | select(. == null) ] | length == 0)
  | {address: $rc.address, type: $rc.type} + $vals
  + (if $rc.type == "aws_iam_role" then
       { expected_inline:   [ $inline[]   | select(.role == $vals.name) | .name ],
         expected_attached: [ $attached[] | select(.role == $vals.name) | .arn ] }
     else {} end)
