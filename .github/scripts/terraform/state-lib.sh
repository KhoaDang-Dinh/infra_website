# shellcheck shell=bash
# Sourced by scripts that read an environment's Terraform state (envs/dev,
# envs/prod) before the plan.
#
# The environment's resources moved from modules/environment into functional
# child modules (modules/environment/moved.tf):
#   module.environment.aws_lb.api  ->  module.environment.module.edge.aws_lb.api
# A state is rewritten to the new addresses by the first apply after that
# change, so until then it still holds the old ones. These helpers take the
# new address and find the resource under either, so an import never adds a
# second copy of something the state already has under its old address.
#
#   STATE        `terraform state list` output; set it (and refresh it after
#                an import) before calling state_addr or state_has.
#   STATE_JSON   optional cache of `terraform show -json` for state_attr.

# legacy_addr <address>: the address before the split.
legacy_addr() {
  sed -E 's/^(module\.environment\.)module\.[a-z0-9_]+\./\1/' <<<"$1"
}

# state_addr <address>: the address this state records the resource under,
# or the given (new) address when the state has neither.
state_addr() {
  local old
  if grep -qxF -- "$1" <<<"${STATE:-}"; then
    printf '%s\n' "$1"
    return
  fi
  old="$(legacy_addr "$1")"
  if grep -qxF -- "$old" <<<"${STATE:-}"; then
    printf '%s\n' "$old"
  else
    printf '%s\n' "$1"
  fi
}

# state_has <address>: the resource is in state under either address.
state_has() {
  grep -qxF -- "$(state_addr "$1")" <<<"${STATE:-}"
}

# state_attr <address> <jq path under .values>: one attribute from the state,
# e.g. state_attr module.environment.module.edge.aws_lb.api .arn
state_attr() {
  local addr json
  addr="$(state_addr "$1")"
  json="${STATE_JSON:-$(terraform show -json)}"
  jq -r --arg a "$addr" "[.. | objects | select(.address? == \$a) | .values$2] | first // empty" <<<"$json"
}
