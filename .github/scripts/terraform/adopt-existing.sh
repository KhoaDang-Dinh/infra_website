#!/usr/bin/env bash
# Resources that already exist in AWS but not in this stack's state: reuse
# them when that keeps the deployment as Terraform defines it, otherwise stop
# (or, with existing_resources=replace-unsafe, delete them so the apply creates
# them fresh). Without this an apply fails on the first "already exists".
#
# Run from envs/dev or envs/prod after `terraform init` and before the plan,
# with the plan's variables. It:
#   1. plans without refresh and lists what the plan would create
#      (adopt/candidates.jq: the types in adopt/registry.sh, names known),
#   2. asks AWS whether each one exists and whether reusing it is safe
#      (adopt/registry.sh),
#   3. writes an import block for each safe one to adopted_existing.tf, which
#      the next plan reads: the import shows in the plan and happens in its
#      apply, never before (plan-only changes nothing),
#   4. repeats while it found new ones (adopting a cluster or a user pool makes
#      the names of what belongs to it known), at most three plans.
# Reusing is safe when Terraform then owns every part of the resource: the plan
# updates it to the configuration in place, and plan-guard.sh still refuses to
# replace protected ones. It is unsafe when a part would stay outside
# Terraform: an IAM role with policies nothing here defines, a bucket name
# another account owns.
#
#   EXISTING_RESOURCES   adopt-safe (default): stop on an unsafe one, listing it.
#                        replace-unsafe: delete unsafe IAM roles first.
#   MIGRATION_MODE       plan-only: report unsafe ones, delete nothing.
#
# Idempotent: in a stack whose state is complete, the plan creates nothing and
# this writes no imports.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=adopt/registry.sh
. "$HERE/adopt/registry.sh"

OUT="${ADOPT_FILE:-adopted_existing.tf}"
POLICY="${EXISTING_RESOURCES:-adopt-safe}"
MODE="${MIGRATION_MODE:-safe}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
case "$POLICY" in adopt-safe|replace-unsafe) ;; *)
  echo "::error::EXISTING_RESOURCES must be adopt-safe or replace-unsafe, not '$POLICY'."; exit 2 ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; rm -f adopt.tfplan' EXIT
rm -f "$OUT"
: >"$WORK/adopted"     # address<TAB>import id
: >"$WORK/unsafe"      # candidate JSON<TAB>reason
: >"$WORK/seen"        # addresses already checked
: >"$WORK/unsafe_roles" # IAM roles not reused: their policies are not either
: >"$WORK/absent_roles" # IAM roles that do not exist: neither do their policies

for pass in 1 2 3; do
  echo "Discovery plan $pass."
  # TF_CLI_ARGS_plan already carries -var-file when one is configured.
  # No refresh: only "is it in state" matters here, and it is much faster.
  if ! "$HERE/terraform-run.sh" plan -refresh=false -out=adopt.tfplan >"$WORK/plan.log"; then
    echo "::error::The discovery plan failed (above); fix it first, the real plan would fail the same way."
    exit 1
  fi
  terraform show -json adopt.tfplan >"$WORK/plan.json"
  # Roles first: a policy is only reused on a role that is.
  jq -c -f "$HERE/adopt/candidates.jq" "$WORK/plan.json" \
    | jq -sc 'sort_by(if .type == "aws_iam_role" then 0 else 1 end)[]' >"$WORK/candidates"

  found=0
  while IFS= read -r candidate; do
    address="$(jq -r .address <<<"$candidate")"
    grep -qxF -- "$address" "$WORK/seen" && continue
    echo "$address" >>"$WORK/seen"
    role="$(jq -r 'select(.type | startswith("aws_iam_role_policy")) | .role' <<<"$candidate")"
    if [ -n "$role" ] && grep -qxF -- "$role" "$WORK/unsafe_roles"; then
      echo "Not reusing $address: its role $role is not reused."
      continue
    fi
    [ -n "$role" ] && grep -qxF -- "$role" "$WORK/absent_roles" && continue
    if ! result="$(check_candidate "$candidate")"; then
      echo "::error::Could not tell whether $address already exists in AWS (error above). Refusing to plan without knowing: a missed one fails the apply with 'already exists'."
      exit 1
    fi
    case "$result" in
      absent)
        jq -r 'select(.type == "aws_iam_role") | .name' <<<"$candidate" >>"$WORK/absent_roles"
        ;;
      adopt$'\t'*)
        id="${result#adopt$'\t'}"
        printf '%s\t%s\n' "$address" "$id" >>"$WORK/adopted"
        printf 'import {\n  to = %s\n  id = %s\n}\n\n' "$address" "$(jq -n --arg s "$id" '$s | gsub("\\$\\{"; "$${") | gsub("%\\{"; "%%{")')" >>"$OUT"
        echo "Reusing $address ($id): it exists in AWS but not in state."
        found=1
        ;;
      unsafe$'\t'*)
        printf '%s\t%s\n' "$candidate" "${result#unsafe$'\t'}" >>"$WORK/unsafe"
        jq -r 'select(.type == "aws_iam_role") | .name' <<<"$candidate" >>"$WORK/unsafe_roles"
        echo "Not reusing $address: ${result#unsafe$'\t'}"
        ;;
      *)
        echo "::error::Unexpected registry answer for $address: $result"
        exit 1
        ;;
    esac
  done <"$WORK/candidates"

  [ "$found" -eq 1 ] || break
done

ADOPTED="$(wc -l <"$WORK/adopted" | tr -d ' ')"
UNSAFE="$(wc -l <"$WORK/unsafe" | tr -d ' ')"
{
  echo "## Existing resources"
  echo
  if [ "$ADOPTED" -eq 0 ] && [ "$UNSAFE" -eq 0 ]; then
    echo "Everything this plan creates is new: nothing to reuse."
  fi
  if [ "$ADOPTED" -gt 0 ]; then
    echo "Reused (imported by this plan, then managed by Terraform):"
    echo
    echo "| Address | Import ID |"
    echo "|---|---|"
    awk -F'\t' '{ printf "| `%s` | `%s` |\n", $1, $2 }' "$WORK/adopted"
    echo
  fi
  if [ "$UNSAFE" -gt 0 ]; then
    echo "Not reused:"
    echo
    cut -f2 "$WORK/unsafe" | sed 's/^/- /'
  fi
} >>"$SUMMARY"

[ "$UNSAFE" -eq 0 ] && exit 0

if [ "$MODE" = plan-only ]; then
  while IFS=$'\t' read -r _ reason; do
    echo "::warning title=Exists in AWS, not reusable::$reason. An apply stops here unless existing_resources=replace-unsafe."
  done <"$WORK/unsafe"
  exit 0
fi

if [ "$POLICY" != replace-unsafe ]; then
  while IFS=$'\t' read -r _ reason; do
    echo "::error title=Exists in AWS, not reusable::$reason."
  done <"$WORK/unsafe"
  echo "::error::Reusing these would leave parts Terraform does not manage. Remove them, or run Apply infrastructure with existing_resources=replace-unsafe to delete them so this apply creates them as configured."
  exit 1
fi

while IFS=$'\t' read -r candidate reason; do
  address="$(jq -r .address <<<"$candidate")"
  if delete_candidate "$candidate"; then
    echo "::notice title=Deleted to recreate::$address ($reason). The apply creates it as configured."
  else
    echo "::error::$address cannot be deleted automatically ($reason). Resolve it by hand."
    exit 1
  fi
done <"$WORK/unsafe"
