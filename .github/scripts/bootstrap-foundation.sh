#!/usr/bin/env bash
# Create or update the shared bootstrap foundation (bootstrap/artifacts) with
# the EC2 runner's instance profile, before any OIDC role is assumed.
#
#   bootstrap-foundation.sh ensure   Apply infrastructure: create it the first
#                                    time, repair it, or apply changed code.
#   bootstrap-foundation.sh sync     Destroy workflows: apply changed code (from
#                                    dev) so a permission fix to the Terraform
#                                    roles reaches AWS before destroy uses
#                                    them; never creates a first bootstrap.
#
# Needs AWS_REGION and TF_CONFIG_S3_URI, and runs from the repository root.
set -euo pipefail

MODE="${1:-ensure}"
case "$MODE" in
  ensure|sync) ;;
  *) echo "::error::Usage: $0 ensure|sync"; exit 1 ;;
esac


ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

# Bootstrap keeps its Terraform state and a completion marker under
# <TF_CONFIG_S3_URI>/bootstrap/, in a bucket you own. That bucket
# exists before bootstrap starts, so state is saved resource by
# resource and a failed bootstrap resumes instead of leaving
# untracked buckets and roles behind.
BOOT_URI=""
if [ -n "${TF_CONFIG_S3_URI:-}" ]; then
  case "$TF_CONFIG_S3_URI" in
    s3://?*) ;;
    *) echo "::error::TF_CONFIG_S3_URI must look like s3://bucket/prefix (got '$TF_CONFIG_S3_URI')."; exit 1 ;;
  esac
  BOOT_URI="${TF_CONFIG_S3_URI%/}/bootstrap"
  BOOT_PATH="${BOOT_URI#s3://}"
  CFG_BUCKET="${BOOT_PATH%%/*}"
  BOOT_PREFIX="${BOOT_PATH#*/}"
  STATE_KEY="$BOOT_PREFIX/artifacts/terraform.tfstate"
  MARKER_KEY="$BOOT_PREFIX/complete.json"
fi

NEED_BOOTSTRAP=false
FIRST_BOOTSTRAP=false   # no completion marker yet
CODE_CHANGED=false      # bootstrap code differs from what was applied
BROKEN=false            # contract or a contract role is missing
need() { echo "$1"; NEED_BOOTSTRAP=true; }

# Fingerprint of the bootstrap code. The marker records it, so a
# change to bootstrap/artifacts (e.g. a trust policy) is applied on
# the next run instead of being skipped.
BOOT_HASH="$(find bootstrap/artifacts -maxdepth 1 -name '*.tf' ! -name backend_s3.tf -print0 \
  | sort -z | xargs -0 cat | sha256sum | cut -d' ' -f1)"

# 1. Completion marker: written only after a successful bootstrap.
if [ -n "$BOOT_URI" ]; then
  if ERR="$(aws s3api head-object --bucket "$CFG_BUCKET" --key "$MARKER_KEY" 2>&1 >/dev/null)"; then
    MARKER_HASH="$(aws s3 cp "s3://$CFG_BUCKET/$MARKER_KEY" - 2>/dev/null \
      | jq -r '.bootstrapHash // empty' 2>/dev/null || true)"
    if [ "$MARKER_HASH" = "$BOOT_HASH" ]; then
      echo "Bootstrap marker found and matches the current bootstrap code."
    else
      need "bootstrap/artifacts differs from the last applied bootstrap (marker ${MARKER_HASH:-has no code hash})."
      CODE_CHANGED=true
    fi
  elif grep -qE '\(404\)|Not Found|NoSuchKey' <<<"$ERR"; then
    need "No bootstrap marker at s3://$CFG_BUCKET/$MARKER_KEY."
    FIRST_BOOTSTRAP=true
  else
    echo "::error::Cannot read s3://$CFG_BUCKET/$MARKER_KEY: $ERR"
    echo "::error::The runner role needs s3:GetObject and s3:ListBucket on $CFG_BUCKET (the axoview-runner-discovery policy grants them)."
    exit 1
  fi
fi

# 2. SSM contract, and 3. every GitHub role it names.
if ! aws ssm get-parameter --name "/axoview/bootstrap/aws_region" \
     --region "$AWS_REGION" >/dev/null 2>&1; then
  need "Bootstrap SSM contract missing."
  BROKEN=true
else
  for key in terraform_dev_role_arn terraform_prod_role_arn deployer_dev_role_arn deployer_prod_role_arn; do
    ROLE_ARN="$(aws ssm get-parameter --name "/axoview/bootstrap/$key" \
      --region "$AWS_REGION" --query Parameter.Value --output text 2>/dev/null || true)"
    if [ -z "$ROLE_ARN" ] || [ "$ROLE_ARN" = "None" ]; then
      need "Contract has no $key."
      BROKEN=true
      continue
    fi
    if ERR="$(aws iam get-role --role-name "${ROLE_ARN##*/}" 2>&1 >/dev/null)"; then
      echo "Role exists: ${ROLE_ARN##*/}"
    elif grep -q NoSuchEntity <<<"$ERR"; then
      need "Contract names ${ROLE_ARN##*/}, but that role does not exist."
      BROKEN=true
    else
      echo "::warning::Cannot verify ${ROLE_ARN##*/} (runner lacks iam:GetRole); assuming it exists."
    fi
  done
fi

if [ "$NEED_BOOTSTRAP" != "true" ]; then
  echo "Bootstrap already complete."
  exit 0
fi

if [ "$MODE" = "sync" ] && { [ -z "$BOOT_URI" ] || [ "$FIRST_BOOTSTRAP" = "true" ]; }; then
  echo "::error::Nothing has been bootstrapped yet (no marker under ${BOOT_URI:-TF_CONFIG_S3_URI}), so there is nothing to destroy with these roles. Run Apply infrastructure first."
  exit 1
fi

# Bootstrap is shared by every environment, so its changes go
# through dev first. Other branches (main) may only create it the
# first time; they never re-apply older or newer bootstrap code over
# what dev applied, which would silently change the prod roles.
if [ "$GITHUB_REF_NAME" != "dev" ] && [ -n "$BOOT_URI" ] && [ "$FIRST_BOOTSTRAP" != "true" ]; then
  if [ "$BROKEN" = "true" ]; then
    echo "::error::Bootstrap is incomplete (see above). Repair it by running Apply infrastructure (target dev) from the dev branch."
    exit 1
  fi
  if [ "$CODE_CHANGED" = "true" ]; then
    APPLIED_SHA="$(aws s3 cp "s3://$CFG_BUCKET/$MARKER_KEY" - 2>/dev/null | jq -r '.gitSha // "unknown"' 2>/dev/null || echo unknown)"
    echo "::warning::bootstrap/artifacts on $GITHUB_REF_NAME differs from the bootstrap applied from dev (commit $APPLIED_SHA). Bootstrap changes are applied from dev; promote dev to $GITHUB_REF_NAME to bring them in line. Continuing with the deployed roles."
    exit 0
  fi
fi

if [ -z "$BOOT_URI" ]; then
  echo "::error::Bootstrap is needed, but TF_CONFIG_S3_URI is not set."
  echo "::error::Set it to a bucket you own (e.g. s3://my-config-bucket/axoview); bootstrap keeps its Terraform state and completion marker under <uri>/bootstrap/."
  exit 1
fi

echo "Bootstrapping with the EC2 instance profile; state in s3://$CFG_BUCKET/$STATE_KEY."

# One-time move of state written by earlier versions of this step.
LEGACY_BUCKET="axoview-terraform-state-$ACCOUNT_ID-$AWS_REGION"
LEGACY_KEY="bootstrap/artifacts/terraform.tfstate"
if ! aws s3api head-object --bucket "$CFG_BUCKET" --key "$STATE_KEY" >/dev/null 2>&1 &&
     aws s3api head-object --bucket "$LEGACY_BUCKET" --key "$LEGACY_KEY" >/dev/null 2>&1; then
  aws s3 cp "s3://$LEGACY_BUCKET/$LEGACY_KEY" "s3://$CFG_BUCKET/$STATE_KEY" --only-show-errors
  echo "Moved existing bootstrap state from s3://$LEGACY_BUCKET/$LEGACY_KEY."
fi

# The S3 backend must be told the bucket's own region.
CFG_REGION="$(aws s3api get-bucket-location --bucket "$CFG_BUCKET" \
  --query LocationConstraint --output text 2>/dev/null || echo "$AWS_REGION")"
case "$CFG_REGION" in
  None|null|"") CFG_REGION="us-east-1" ;;
  EU) CFG_REGION="eu-west-1" ;;
esac

cd bootstrap/artifacts

# Generated here, not committed: running bootstrap by hand from a
# trusted shell still works with local state.
printf 'terraform {\n  backend "s3" {}\n}\n' > backend_s3.tf

export TF_VAR_aws_region="$AWS_REGION"
export TF_VAR_config_s3_uri="$TF_CONFIG_S3_URI"

terraform init -input=false -reconfigure \
  -backend-config="bucket=$CFG_BUCKET" \
  -backend-config="key=$STATE_KEY" \
  -backend-config="region=$CFG_REGION" \
  -backend-config="use_lockfile=true"

# Reuse an existing GitHub OIDC provider only when this state does not
# manage it. If bootstrap created it, passing its ARN would flip the
# resource's count to 0 and Terraform would delete the provider,
# breaking every OIDC login.
if terraform state list 2>/dev/null | grep -qF 'aws_iam_openid_connect_provider.github[0]'; then
  echo "GitHub OIDC provider is managed by bootstrap; leaving it to Terraform."
else
  OIDC_ARN="$(aws iam list-open-id-connect-providers \
    --query "OpenIDConnectProviderList[?contains(Arn, 'token.actions.githubusercontent.com')].Arn | [0]" \
    --output text)"
  if [ -n "$OIDC_ARN" ] && [ "$OIDC_ARN" != "None" ]; then
    export TF_VAR_github_oidc_provider_arn="$OIDC_ARN"
  fi
fi
"$GITHUB_WORKSPACE/.github/scripts/terraform-run.sh" plan -out=tfplan
if ! "$GITHUB_WORKSPACE/.github/scripts/terraform-run.sh" apply -auto-approve tfplan; then
  echo "::error::Bootstrap apply failed. Its state is saved in s3://$CFG_BUCKET/$STATE_KEY, so re-running resumes where it stopped."
  echo "::error::Check that the EC2 role still has the bootstrap policy attached."
  exit 1
fi

aws ssm get-parameter --name "/axoview/bootstrap/aws_region" --region "$AWS_REGION" >/dev/null

jq -n \
  --arg completedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg gitSha "$GITHUB_SHA" \
  --arg run "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID" \
  --arg account "$ACCOUNT_ID" \
  --arg region "$AWS_REGION" \
  --arg bootstrapHash "$BOOT_HASH" \
  '{completedAt: $completedAt, gitSha: $gitSha, run: $run, account: $account, region: $region, bootstrapHash: $bootstrapHash}' \
  | aws s3 cp - "s3://$CFG_BUCKET/$MARKER_KEY" --content-type application/json --only-show-errors
echo "Wrote bootstrap marker s3://$CFG_BUCKET/$MARKER_KEY."

# Roles and trust policies created just now take a short while to
# reach STS; assuming them immediately fails with "Not authorized to
# perform sts:AssumeRoleWithWebIdentity".
echo "Waiting 60s for new IAM roles to propagate to STS."
sleep 60
