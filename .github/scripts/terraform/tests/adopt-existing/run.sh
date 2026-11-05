#!/usr/bin/env bash
# Tests for adopt-existing.sh with a stubbed terraform (fixture plan.json) and
# AWS CLI (bin/aws, answering from a list of what "exists"). No AWS access.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../adopt-existing.sh"
export PATH="$HERE/bin:$PATH" AWS_REGION=ap-southeast-1 FIXTURE="$HERE/plan.json"
fails=0

# run_case <name> <expected exit> <existing...>: runs the script in a temp stack
# directory; sets OUTPUT, IMPORTS (to = id lines) and CALLS_LOG.
run_case() {
  local name="$1" want="$2" dir rc=0
  shift 2
  dir="$(mktemp -d)"
  printf '%s\n' "$@" >"$dir/existing"
  export EXISTING="$dir/existing" CALLS="$dir/calls" GITHUB_STEP_SUMMARY="$dir/summary"
  : >"$CALLS"
  OUTPUT="$(cd "$dir" && bash "$SCRIPT" 2>&1)" || rc=$?
  IMPORTS="$(cd "$dir" && awk '/^  to = /{to=$3} /^  id = /{print to " = " $3}' adopted_existing.tf 2>/dev/null || true)"
  CALLS_LOG="$(cat "$CALLS")"
  SUMMARY_TEXT="$(cat "$dir/summary" 2>/dev/null || true)"
  rm -rf "$dir"
  if [ "$rc" -ne "$want" ]; then
    echo "FAIL $name: exit $rc, expected $want"; echo "$OUTPUT" | sed 's/^/    /'
    fails=$((fails + 1)); return 1
  fi
}
expect() {   # expect <name> <grep -F pattern> <text> [absent]
  if grep -qF -- "$2" <<<"$3"; then [ "${4:-}" != absent ] && return 0
  else [ "${4:-}" = absent ] && return 0; fi
  echo "FAIL $1: '$2' $([ "${4:-}" = absent ] && echo 'found' || echo 'missing')"
  echo "$3" | sed 's/^/    /'
  fails=$((fails + 1))
}
ok() { echo "ok   $1"; }

EXISTING_RESOURCES=adopt-safe MIGRATION_MODE=safe
export EXISTING_RESOURCES MIGRATION_MODE

# 1. A new environment: nothing exists, nothing is imported, one discovery plan.
if run_case "new environment" 0 ""; then
  expect "new environment: no imports" "to =" "$IMPORTS" absent
  expect "new environment: one plan" "plan" "$CALLS_LOG"
  [ "$(grep -c '^plan' <<<"$CALLS_LOG")" = 1 ] || { echo "FAIL new environment: more than one plan"; fails=$((fails + 1)); }
  expect "new environment: summary" "nothing to reuse" "$SUMMARY_TEXT"
  ok "new environment"
fi

# 2. Leftovers that are safe to reuse: each becomes an import with the right ID.
if run_case "safe reuse" 0 \
    "loggroup /aws/containerinsights/axoview-dev/host" \
    "ssm /axoview/dev/deployment/vpc_id" \
    "role axoview-dev-lb-controller inline=axoview-dev-lb-controller-targets" \
    "bucket axoview-dev-frontend-123456789012"; then
  expect "log group" 'container_insights["host"] = "/aws/containerinsights/axoview-dev/host"' "$IMPORTS"
  expect "absent log group stays a create" 'container_insights["application"]' "$IMPORTS" absent
  expect "ssm parameter" 'aws_ssm_parameter.deployment["vpc_id"] = "/axoview/dev/deployment/vpc_id"' "$IMPORTS"
  expect "role" 'aws_iam_role.lb_controller = "axoview-dev-lb-controller"' "$IMPORTS"
  expect "inline policy, role resolved from the configuration" \
    'aws_iam_role_policy.lb_controller = "axoview-dev-lb-controller:axoview-dev-lb-controller-targets"' "$IMPORTS"
  expect "bucket" 'aws_s3_bucket.frontend = "axoview-dev-frontend-123456789012"' "$IMPORTS"
  expect "types outside the registry are not looked up" "sns" "$CALLS_LOG" absent
  expect "resources already in state are not looked up" "axoview-dev-api" "$CALLS_LOG" absent
  ok "safe reuse"
fi

# 3. A role with a policy nothing here defines is not reused (nor its policies).
UNSAFE_ROLE="role axoview-dev-image-updater inline=axoview-dev-image-updater-ecr attached=arn:aws:iam::aws:policy/AdministratorAccess"
if run_case "unsafe role stops the apply" 1 "$UNSAFE_ROLE"; then
  expect "unsafe: reason" "attached policy arn:aws:iam::aws:policy/AdministratorAccess" "$OUTPUT"
  expect "unsafe: role not imported" "aws_iam_role.image_updater" "$IMPORTS" absent
  expect "unsafe: its policy not imported" "aws_iam_role_policy.image_updater" "$IMPORTS" absent
  expect "unsafe: nothing deleted" "delete-role" "$CALLS_LOG" absent
  ok "unsafe role stops the apply"
fi
if MIGRATION_MODE=plan-only run_case "unsafe role in plan-only" 0 "$UNSAFE_ROLE"; then
  expect "plan-only: warning" "::warning" "$OUTPUT"
  expect "plan-only: nothing deleted" "delete-role" "$CALLS_LOG" absent
  ok "unsafe role in plan-only"
fi
if EXISTING_RESOURCES=replace-unsafe run_case "unsafe role replaced" 0 "$UNSAFE_ROLE"; then
  expect "replace: detaches" "iam detach-role-policy --role-name axoview-dev-image-updater --policy-arn arn:aws:iam::aws:policy/AdministratorAccess" "$CALLS_LOG"
  expect "replace: deletes inline" "iam delete-role-policy --role-name axoview-dev-image-updater --policy-name axoview-dev-image-updater-ecr" "$CALLS_LOG"
  expect "replace: deletes the role" "iam delete-role --role-name axoview-dev-image-updater" "$CALLS_LOG"
  expect "replace: not imported" "aws_iam_role" "$IMPORTS" absent
  ok "unsafe role replaced"
fi

# 4. Adopting the cluster makes its add-on's name known: a second plan finds it.
if run_case "cluster chain" 0 "cluster axoview-dev" "addon axoview-dev eks-pod-identity-agent"; then
  expect "chain: cluster" 'aws_eks_cluster.this = "axoview-dev"' "$IMPORTS"
  expect "chain: add-on on the second plan" 'aws_eks_addon.pod_identity = "axoview-dev:eks-pod-identity-agent"' "$IMPORTS"
  [ "$(grep -c '^plan' <<<"$CALLS_LOG")" = 3 ] || { echo "FAIL cluster chain: expected 3 plans"; fails=$((fails + 1)); }
  ok "cluster chain"
fi

# 5. A bucket name another account owns can be neither reused nor deleted.
if run_case "foreign bucket" 1 "bucket403 axoview-dev-frontend-123456789012"; then
  expect "foreign bucket: reason" "exists in another AWS account" "$OUTPUT"
  ok "foreign bucket"
fi
if EXISTING_RESOURCES=replace-unsafe run_case "foreign bucket, replace-unsafe" 1 "bucket403 axoview-dev-frontend-123456789012"; then
  expect "foreign bucket: by hand" "cannot be deleted automatically" "$OUTPUT"
  ok "foreign bucket, replace-unsafe"
fi

# 6. AWS cannot be asked: fail closed, never treat it as "absent".
if AWS_FAIL=1 run_case "aws error" 1 ""; then
  expect "aws error: refuses" "Refusing to plan without knowing" "$OUTPUT"
  ok "aws error"
fi

# 7. A bad setting is rejected.
if EXISTING_RESOURCES=yolo run_case "bad setting" 2 ""; then ok "bad setting"; fi

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "All adopt-existing tests passed."
