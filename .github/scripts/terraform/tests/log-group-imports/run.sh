#!/usr/bin/env bash
# Deterministic tests for the AWS log-group discovery that feeds Terraform
# import blocks. Run without AWS credentials or a cluster.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/envs/dev" "$tmp/envs/prod"

cat > "$tmp/bin/aws" <<'AWS'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == logs && "$2" == describe-log-groups ]]
shift 2
name=""
while (( $# )); do
  case "$1" in
    --log-group-name-prefix) name="$2"; shift 2 ;;
    *) shift ;;
  esac
done
case "${AWS_TEST_MODE:-none}" in
  error) echo "AccessDeniedException" >&2; exit 254 ;;
  none) echo None ;;
  all) echo "$name" ;;
  application-only)
    [[ "$name" == */application ]] && echo "$name" || echo None ;;
  prefix-collision)
    echo "${name}-unrelated" ;;
  *) echo "unknown AWS_TEST_MODE" >&2; exit 2 ;;
esac
AWS
chmod +x "$tmp/bin/aws"
export PATH="$tmp/bin:$PATH" AWS_REGION=ap-southeast-1 GITHUB_ENV="$tmp/results"
script="$repo_root/.github/scripts/terraform/discover-existing-log-groups.sh"

run_case() {
  local name="$1" dir="$2" mode="$3" expected="$4"
  : > "$GITHUB_ENV"
  if ! (cd "$tmp/envs/$dir" && AWS_TEST_MODE="$mode" bash "$script") > "$tmp/log" 2>&1; then
    echo "FAIL $name: discovery failed"; cat "$tmp/log"; exit 1
  fi
  local value
  value="$(sed -n 's/^TF_VAR_existing_container_insights_log_groups=//p' "$GITHUB_ENV")"
  [[ "$value" == "$expected" ]] || {
    echo "FAIL $name: got '$value' expected '$expected'"; exit 1;
  }
  echo "ok $name"
}

run_case "fresh environment" dev none '[]'
run_case "partial existing" dev application-only '["application"]'
run_case "all existing" dev all '["application","dataplane","host","performance"]'
run_case "prod naming" prod application-only '["application"]'
: > "$GITHUB_ENV"
if (cd "$tmp/envs/dev" && AWS_TEST_MODE=prefix-collision bash "$script") > "$tmp/log" 2>&1; then
  echo "FAIL unexpected prefix match must stop workflow"; exit 1
fi
[[ ! -s "$GITHUB_ENV" ]] || { echo "FAIL prefix collision wrote misleading Terraform variables"; exit 1; }
grep -q '::error::Unexpected DescribeLogGroups result' "$tmp/log"
echo "ok unexpected prefix match fails closed"

: > "$GITHUB_ENV"
if (cd "$tmp/envs/dev" && AWS_TEST_MODE=error bash "$script") > "$tmp/log" 2>&1; then
  echo "FAIL AWS lookup error must stop workflow"; exit 1
fi
[[ ! -s "$GITHUB_ENV" ]] || { echo "FAIL AWS lookup error wrote misleading Terraform variables"; exit 1; }
grep -q '::error::Could not inspect CloudWatch' "$tmp/log"
echo "ok lookup error fails closed"
