#!/usr/bin/env bash
# Migration guard (docs/breaking-changes.md). Reads a saved plan and refuses to
# apply one that deletes or replaces a resource that traffic or data depends
# on: an in-place swap of those has no way back, and is how a target group
# swap took prod down.
#
#   plan-guard.sh [plan file, default tfplan]      (from envs/<env>, after plan)
#
#   MIGRATION_MODE  safe (default): fail on any protected delete or replace
#                   allow-replace:  allow the addresses in ALLOW_REPLACE, fail
#                                   on any other protected one
#                   plan-only:      report only; the workflow does not apply
#   ALLOW_REPLACE   addresses, separated by spaces, commas or newlines, exactly
#                   as this script prints them (e.g.
#                   module.environment.module.edge.aws_lb_target_group.api_pods)
#   ALLOW_MIGRATE   true: also allow deleting or replacing EKS node groups, in
#                   any mode (a CPU architecture switch, t4g <-> t3, replaces
#                   them). Every other protected resource stays guarded.
#
# Every delete and replace goes to the step summary, protected or not.
set -euo pipefail

PLAN="${1:-tfplan}"
MODE="${MIGRATION_MODE:-safe}"
case "$MODE" in
  safe|allow-replace|plan-only) ;;
  *) echo "::error::MIGRATION_MODE must be safe, allow-replace or plan-only. Got: $MODE"; exit 1 ;;
esac

# Resource types whose delete or replace breaks traffic or loses data.
PROTECTED='[
  "aws_lb", "aws_lb_listener", "aws_lb_target_group",
  "aws_cloudfront_distribution",
  "aws_cognito_user_pool", "aws_cognito_user_pool_client",
  "aws_dynamodb_table", "aws_s3_bucket",
  "aws_eks_cluster", "aws_eks_node_group",
  "aws_vpc", "aws_subnet"
]'

# Resource types ALLOW_MIGRATE lets through: the nodes are replaced, the
# cluster, its endpoint and the workloads' state are not.
MIGRATABLE='["aws_eks_node_group"]'
case "${ALLOW_MIGRATE:-false}" in
  true) ALLOW_MIGRATE=true ;;
  false | "") ALLOW_MIGRATE=false ;;
  *) echo "::error::ALLOW_MIGRATE must be true or false. Got: $ALLOW_MIGRATE"; exit 1 ;;
esac

ALLOWED_JSON="$(tr ', ' '\n\n' <<<"${ALLOW_REPLACE:-}" | sed '/^$/d' | jq -R . | jq -s .)"
if [ "$MODE" = allow-replace ] && [ "$ALLOWED_JSON" = "[]" ]; then
  echo "::error::migration_mode allow-replace needs allow_replace: the addresses that may be deleted or replaced."
  exit 1
fi

PLAN_JSON="$(terraform show -json "$PLAN")"

# address, action, protected, allowed (TSV), for every delete and replace.
ROWS="$(jq -r --argjson protected "$PROTECTED" --argjson allowed "$ALLOWED_JSON" \
  --argjson migratable "$MIGRATABLE" --argjson migrate "$ALLOW_MIGRATE" '
  .resource_changes[]?
  | select(.mode == "managed" and (.change.actions | index("delete")))
  | [ .address,
      (if (.change.actions | length) > 1 then "replace" else "delete" end),
      (if (.type as $t | $protected | index($t)) then "yes" else "no" end),
      (if (.address as $a | $allowed | index($a)) then "yes"
       elif $migrate and (.type as $t | $migratable | index($t)) then "yes (allow_migrate)"
       else "no" end) ]
  | @tsv' <<<"$PLAN_JSON")"

COUNTS="$(jq -r '[.resource_changes[]? | select(.mode == "managed") | .change.actions] as $a
  | "\([$a[] | select(index("create") and (index("delete") | not))] | length) to add, \([$a[] | select(. == ["update"])] | length) to change, \([$a[] | select(index("delete") and (index("create") | not))] | length) to destroy, \([$a[] | select(index("delete") and index("create"))] | length) to replace, \([.resource_changes[]? | select(.change.importing != null)] | length) to import"' <<<"$PLAN_JSON")"

BLOCKED="$(awk -F'\t' '$3 == "yes" && $4 == "no" { print $1 " (" $2 ")" }' <<<"$ROWS")"

{
  echo "## Migration guard ($MODE$([ "$ALLOW_MIGRATE" = true ] && echo ", allow_migrate"))"
  echo
  echo "Plan: $COUNTS."
  echo
  if [ -z "$ROWS" ]; then
    echo "Nothing is deleted or replaced."
  else
    echo "| Address | Action | Protected | Allowed |"
    echo "|---|---|---|---|"
    awk -F'\t' '{ printf "| `%s` | %s | %s | %s |\n", $1, $2, $3, $4 }' <<<"$ROWS"
  fi
  echo
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
echo "Plan: $COUNTS."
[ -z "$ROWS" ] || awk -F'\t' '{ print "  " $2 ": " $1 (($3 == "yes") ? "  [protected" (($4 == "no") ? "]" : (($4 == "yes") ? ", allowed]" : ", allowed by allow_migrate]")) : "") }' <<<"$ROWS"

# Allowed addresses the plan does not touch: probably a typo.
UNUSED="$(jq -r --argjson allowed "$ALLOWED_JSON" '
  [.resource_changes[]? | select(.change.actions | index("delete")) | .address] as $hit
  | $allowed[] | select(. as $a | $hit | index($a) | not)' <<<"$PLAN_JSON")"
if [ -n "$UNUSED" ]; then
  echo "::warning title=allow_replace::Not deleted or replaced by this plan, so allowing them did nothing: $(tr '\n' ' ' <<<"$UNUSED")"
fi

if [ -z "$BLOCKED" ]; then
  echo "Migration guard: no protected resource is deleted or replaced without being allowed."
  exit 0
fi

LIST="$(tr '\n' ';' <<<"$BLOCKED" | sed 's/;$//; s/;/; /g')"
if [ "$MODE" = plan-only ]; then
  echo "::warning title=Migration guard::An apply in safe mode would refuse this plan. It deletes or replaces: $LIST"
  exit 0
fi
HINT="re-run with migration_mode allow-replace and allow_replace set to those addresses"
if [ "$ALLOW_MIGRATE" = false ] && jq -e --argjson migratable "$MIGRATABLE" \
    '[.resource_changes[]? | select(.change.actions | index("delete")) | .type] as $t | $migratable | any(. as $m | $t | index($m))' \
    <<<"$PLAN_JSON" >/dev/null; then
  HINT="$HINT; for EKS node groups only (a node architecture switch), allow_migrate is enough"
fi
echo "::error title=Migration guard::This plan deletes or replaces resources traffic or data depend on: $LIST. Prefer expand, migrate, contract (docs/breaking-changes.md). If this is intended, $HINT."
exit 1
