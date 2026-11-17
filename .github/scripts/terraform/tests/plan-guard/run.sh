#!/usr/bin/env bash
# Tests for plan-guard.sh with a stubbed terraform printing fixture plans:
# node group replacements (an architecture switch), alone and with an ALB.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../../plan-guard.sh"
export PATH="$HERE/bin:$PATH"
fails=0

# run_case <name> <expected exit> <fixture> [VAR=value...]: sets OUTPUT.
run_case() {
  local name="$1" want="$2" fixture="$3" rc=0
  shift 3
  OUTPUT="$(env -u MIGRATION_MODE -u ALLOW_REPLACE -u ALLOW_MIGRATE \
    GITHUB_STEP_SUMMARY=/dev/null FIXTURE="$HERE/$fixture" "$@" bash "$SCRIPT" tfplan 2>&1)" || rc=$?
  if [ "$rc" -ne "$want" ]; then
    echo "FAIL $name: exit $rc, expected $want"; echo "$OUTPUT" | sed 's/^/    /'
    fails=$((fails + 1)); return 1
  fi
}
expect() {   # expect <name> <grep -F pattern> [absent]
  if grep -qF -- "$2" <<<"$OUTPUT"; then [ "${3:-}" != absent ] && return 0
  else [ "${3:-}" = absent ] && return 0; fi
  echo "FAIL $1: '$2' $([ "${3:-}" = absent ] && echo 'found' || echo 'missing')"
  echo "$OUTPUT" | sed 's/^/    /'
  fails=$((fails + 1)); return 1
}
ok() { echo "ok   $1"; }

n="safe refuses a node group replacement and points to allow_migrate"
if run_case "$n" 1 nodes.json; then
  expect "$n" "aws_eks_node_group.this (replace)"
  expect "$n" "allow_migrate is enough" && ok "$n"
fi

n="allow_migrate lets node groups through in safe mode"
if run_case "$n" 0 nodes.json ALLOW_MIGRATE=true; then
  expect "$n" "[protected, allowed by allow_migrate]" && ok "$n"
fi

n="allow_migrate does not allow other protected resources"
if run_case "$n" 1 nodes-and-lb.json ALLOW_MIGRATE=true; then
  expect "$n" "aws_lb.this (replace)"
  expect "$n" "aws_eks_node_group.this (replace)" absent && ok "$n"
fi

n="allow_migrate with allow-replace for the rest"
if run_case "$n" 0 nodes-and-lb.json ALLOW_MIGRATE=true MIGRATION_MODE=allow-replace \
    ALLOW_REPLACE=module.environment.module.edge.aws_lb.this; then ok "$n"; fi

n="allow_migrate=false keeps the guard"
if run_case "$n" 1 nodes.json ALLOW_MIGRATE=false; then ok "$n"; fi

n="a bad allow_migrate value fails"
if run_case "$n" 1 nodes.json ALLOW_MIGRATE=yes; then
  expect "$n" "ALLOW_MIGRATE must be true or false" && ok "$n"
fi

n="plan-only reports without failing"
if run_case "$n" 0 nodes.json MIGRATION_MODE=plan-only; then
  expect "$n" "would refuse this plan" && ok "$n"
fi

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "All migration guard tests passed."
