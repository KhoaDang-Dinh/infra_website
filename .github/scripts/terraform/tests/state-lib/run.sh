#!/usr/bin/env bash
# Tests for state-lib.sh: a state written before the module split (old
# addresses) and one written after (new addresses) must resolve to the same
# resources, so a pre-plan import never adds a second copy. No Terraform or AWS.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../state-lib.sh
. "$here/../../state-lib.sh"

fails=0
check() {   # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: expected '$2', got '$3'"
    fails=$((fails + 1))
  fi
}

NEW_LB='module.environment.module.edge.aws_lb.api'
NEW_IDP='module.environment.module.identity.aws_cognito_identity_provider.google[0]'
NEW_SSM='module.environment.aws_ssm_parameter.deployment["vpc_id"]'

check "legacy address" 'module.environment.aws_lb.api' "$(legacy_addr "$NEW_LB")"
check "legacy keeps the index" 'module.environment.aws_cognito_identity_provider.google[0]' "$(legacy_addr "$NEW_IDP")"
check "composition address unchanged" "$NEW_SSM" "$(legacy_addr "$NEW_SSM")"

# --- before the split -------------------------------------------------------------
STATE='module.environment.aws_lb.api
module.environment.aws_ssm_parameter.deployment["vpc_id"]'
STATE_JSON='{"values":{"root_module":{"child_modules":[{"address":"module.environment","resources":[
  {"address":"module.environment.aws_lb.api","values":{"arn":"arn:old"}}]}]}}}'
check "old state: found under the old address" 'module.environment.aws_lb.api' "$(state_addr "$NEW_LB")"
state_has "$NEW_LB" && r=yes || r=no
check "old state: has it" yes "$r"
state_has "$NEW_IDP" && r=yes || r=no
check "old state: missing stays missing" no "$r"
check "old state: missing resolves to the new address" "$NEW_IDP" "$(state_addr "$NEW_IDP")"
check "old state: attribute" 'arn:old' "$(state_attr "$NEW_LB" .arn)"
state_has "$NEW_SSM" && r=yes || r=no
check "old state: composition resource" yes "$r"

# --- after the split --------------------------------------------------------------
STATE='module.environment.module.edge.aws_lb.api'
STATE_JSON='{"values":{"root_module":{"child_modules":[{"address":"module.environment","child_modules":[
  {"address":"module.environment.module.edge","resources":[
    {"address":"module.environment.module.edge.aws_lb.api","values":{"arn":"arn:new","subnets":["a","b"]}}]}]}]}}}'
check "new state: found under the new address" "$NEW_LB" "$(state_addr "$NEW_LB")"
check "new state: nested attribute" 'arn:new' "$(state_attr "$NEW_LB" .arn)"
check "new state: attribute path" 'b' "$(state_attr "$NEW_LB" '.subnets[1]')"
check "new state: missing attribute is empty" '' "$(state_attr "$NEW_IDP" .id)"

# --- empty state (new environment) ----------------------------------------------------
STATE=''
state_has "$NEW_LB" && r=yes || r=no
check "empty state" no "$r"

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "All state-lib tests passed."
