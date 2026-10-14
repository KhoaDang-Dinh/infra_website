#!/usr/bin/env bash
# The shared bootstrap foundation (bootstrap/artifacts), built and torn down by
# the EC2 runner's instance profile, never by an OIDC role: it is what creates
# the OIDC roles. Build and teardown share the same state location, backend
# setup and inputs (below), so destroy sees exactly what apply built.
#
#   bootstrap-foundation.sh apply     Apply infrastructure, before any OIDC role is
#                                     assumed: create the first time, repair, or
#                                     apply changed code (from dev).
#   bootstrap-foundation.sh destroy   Destroy shared infrastructure, last, after the
#                                     environments and global/dns are gone.
#
# Order: build = bootstrap -> global -> dev/prod; destroy is the exact reverse.
# Needs AWS_REGION and TF_CONFIG_S3_URI, and runs from the repository root.
set -euo pipefail

CMD="${1:-apply}"
case "$CMD" in
  apply|destroy) ;;
  *) echo "::error::Usage: $0 apply|destroy"; exit 1 ;;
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

if [ "$CMD" = "apply" ]; then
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
fi

if [ "$CMD" = "destroy" ]; then
  if [ -z "$BOOT_URI" ]; then
    echo "::error::TF_CONFIG_S3_URI is not set; the bootstrap state lives under <uri>/bootstrap/."
    exit 1
  fi
  if ! aws s3api head-object --bucket "$CFG_BUCKET" --key "$STATE_KEY" >/dev/null 2>&1; then
    echo "::error::No bootstrap state at s3://$CFG_BUCKET/$STATE_KEY; Terraform cannot destroy what it does not track."
    exit 1
  fi
fi

# ---- Shared by apply and destroy: same backend, same inputs. ----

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

if [ "$CMD" = "destroy" ]; then
  STATE_JSON="$(terraform show -json)"
  name_of() {
    jq -r --arg a "$1" --arg k "$2" \
      '[.. | objects | select(.address? == $a) | .values[$k]] | first // empty' <<<"$STATE_JSON"
  }
  ARTIFACT_BUCKET="$(name_of aws_s3_bucket.artifacts bucket)"
  STATE_BUCKET="$(name_of aws_s3_bucket.terraform_state bucket)"
  ECR_REPOSITORY="$(name_of aws_ecr_repository.backend name)"
  POLICY_ARN="$(name_of aws_iam_policy.runner_discovery arn)"

  # Every stack built on top keeps its state in this bucket; tear down only
  # once they are all empty (reverse of the build order).
  if [ -n "$STATE_BUCKET" ] && aws s3api head-bucket --bucket "$STATE_BUCKET" >/dev/null 2>&1; then
    for key in envs/dev envs/prod global/dns; do
      if aws s3api head-object --bucket "$STATE_BUCKET" --key "$key/terraform.tfstate" >/dev/null 2>&1; then
        n="$(aws s3 cp "s3://$STATE_BUCKET/$key/terraform.tfstate" - | jq '[.resources[]? | select(.mode == "managed")] | length')"
        if [ "$n" -gt 0 ]; then
          echo "::error::$key still has $n managed resources; destroy it before bootstrap."
          exit 1
        fi
      fi
    done
  fi

  # The marker is written last on build, so it goes first on teardown (after the checks above, before
  # anything is deleted): a
  # teardown that stops halfway is never mistaken for a complete bootstrap,
  # and the next Apply resumes from the state.
  aws s3api delete-object --bucket "$CFG_BUCKET" --key "$MARKER_KEY" >/dev/null
  echo "Removed bootstrap marker s3://$CFG_BUCKET/$MARKER_KEY."

  # Terraform cannot delete a managed policy that is still attached.
  if [ -n "$POLICY_ARN" ] && aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
    for kind in Roles Users Groups; do
      for name in $(aws iam list-entities-for-policy --policy-arn "$POLICY_ARN" \
                      --query "Policy${kind}[].${kind%s}Name" --output text); do
        [ "$name" = "None" ] && continue
        case "$kind" in
          Roles)  aws iam detach-role-policy  --role-name  "$name" --policy-arn "$POLICY_ARN" ;;
          Users)  aws iam detach-user-policy  --user-name  "$name" --policy-arn "$POLICY_ARN" ;;
          Groups) aws iam detach-group-policy --group-name "$name" --policy-arn "$POLICY_ARN" ;;
        esac
        echo "Detached $POLICY_ARN from ${kind%s} $name."
      done
    done
  fi

  # The buckets and the ECR repository are not force_destroy, so empty them
  # first. Published releases were guarded before this job started.
  purge_bucket() {
    local bucket="$1" err page payload
    [ -n "$bucket" ] || return 0
    if ! err="$(aws s3api head-bucket --bucket "$bucket" 2>&1 >/dev/null)"; then
      grep -qE '\(404\)|Not Found|NoSuchBucket' <<<"$err" && return 0
      echo "::error::Cannot check bucket $bucket: $err"
      exit 1
    fi
    while true; do
      page="$(aws s3api list-object-versions --bucket "$bucket" --max-items 1000 --output json)"
      payload="$(jq -c '{Objects: ([.Versions[]?, .DeleteMarkers[]?] | map({Key, VersionId})), Quiet: true}' <<<"$page")"
      [ "$(jq '.Objects | length' <<<"$payload")" -eq 0 ] && break
      aws s3api delete-objects --bucket "$bucket" --delete "$payload" >/dev/null
    done
    echo "Emptied s3://$bucket."
  }
  purge_bucket "$STATE_BUCKET"
  purge_bucket "$ARTIFACT_BUCKET"

  if [ -n "$ECR_REPOSITORY" ]; then
    if ERR="$(aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" 2>&1 >/dev/null)"; then
      while true; do
        IDS="$(aws ecr list-images --repository-name "$ECR_REPOSITORY" --max-items 100 --query imageIds --output json)"
        [ "$(jq 'length' <<<"$IDS")" -eq 0 ] && break
        aws ecr batch-delete-image --repository-name "$ECR_REPOSITORY" --image-ids "$IDS" >/dev/null
      done
      echo "Emptied ECR repository $ECR_REPOSITORY."
    elif ! grep -q RepositoryNotFoundException <<<"$ERR"; then
      echo "::error::Cannot check ECR repository $ECR_REPOSITORY: $ERR"
      exit 1
    fi
  fi

  "$GITHUB_WORKSPACE/.github/scripts/terraform-run.sh" plan -destroy -out=destroy.tfplan
  terraform show -json destroy.tfplan > destroy-plan.json
  CHANGES="$(jq '[.resource_changes[]? | select((.change.actions | index("create")) or (.change.actions | index("update")))] | length' destroy-plan.json)"
  if [ "$CHANGES" -ne 0 ]; then
    echo "::error::Bootstrap destroy plan unexpectedly contains create/update actions."
    exit 1
  fi
  DELETES="$(jq '[.resource_changes[]? | select(.change.actions | index("delete"))] | length' destroy-plan.json)"
  echo "Terraform plans to delete $DELETES bootstrap resources."
  if [ -n "${GITHUB_ENV:-}" ]; then echo "deletes=$DELETES" >> "$GITHUB_ENV"; fi

  if ! "$GITHUB_WORKSPACE/.github/scripts/terraform-run.sh" apply -auto-approve destroy.tfplan; then
    echo "::error::Bootstrap destroy failed. Its state is in s3://$CFG_BUCKET/$STATE_KEY, so re-running resumes."
    echo "::error::Check that the EC2 role still has the bootstrap policy attached."
    exit 1
  fi

  REMAINING="$(terraform state list)"
  if [ -n "$REMAINING" ]; then
    echo "::error::Bootstrap state still lists resources:"
    echo "$REMAINING"
    exit 1
  fi
  if aws ssm get-parameter --name /axoview/bootstrap/aws_region --region "$AWS_REGION" >/dev/null 2>&1; then
    echo "::error::SSM bootstrap contract still exists after destroy."
    exit 1
  fi
  echo "Bootstrap destroyed. Rebuild with Apply infrastructure; bootstrap runs again automatically."
  exit 0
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
