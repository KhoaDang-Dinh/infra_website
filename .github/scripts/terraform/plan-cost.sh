#!/usr/bin/env bash
# Monthly cost of this stack before and after a saved plan, with Infracost
# (open source CLI; prices from its free API, key in INFRACOST_API_KEY).
# Usage assumptions (NAT traffic, ALB load, logs...) are in
# infracost-usage.yml at the repository root; see docs/cost.md for what it
# cannot see (Container Insights, Spot discounts).
#
#   plan-cost.sh [plan file, default tfplan]        (from envs/<env>, after plan)
#
# Writes the breakdown to the step summary and one notice with the totals.
# Only resource attributes needed for pricing leave the runner; the dashboard
# upload (Infracost Cloud) is off.
set -euo pipefail

PLAN="${1:-tfplan}"
ROOT="$(git rev-parse --show-toplevel)"
ENV_NAME="$(basename "$PWD")"
export INFRACOST_ENABLE_CLOUD=false INFRACOST_SKIP_UPDATE_CHECK=true INFRACOST_NO_COLOR=true

if [ -z "${INFRACOST_API_KEY:-}" ]; then
  echo "::notice title=Cost::Skipped: add the free INFRACOST_API_KEY secret (infracost.io) to price plans."
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# The plan JSON holds every planned value; it stays in this temp folder.
terraform show -json "$PLAN" > "$work/plan.json"

infracost diff --path "$work/plan.json" --project-name "$ENV_NAME" \
  --usage-file "$ROOT/infracost-usage.yml" \
  --format json --out-file "$work/infracost.json"

{
  echo "## Cost of this plan ($ENV_NAME)"
  echo
  infracost output --path "$work/infracost.json" --format github-comment --show-skipped
  echo
} >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"

jq -r '"::notice title=Monthly cost (\(.projects[0].name // "stack"))::$\(.pastTotalMonthlyCost // "0" | tonumber | . * 100 | round / 100) now, $\(.totalMonthlyCost // "0" | tonumber | . * 100 | round / 100) after this plan (\(if ((.diffTotalMonthlyCost // "0") | tonumber) >= 0 then "+" else "" end)$\(.diffTotalMonthlyCost // "0" | tonumber | . * 100 | round / 100)/month). Usage-based items use infracost-usage.yml."' "$work/infracost.json"
