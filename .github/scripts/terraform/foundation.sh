#!/usr/bin/env bash
# The shared foundation under dev and prod, built and torn down by the EC2
# runner's instance profile, never by an OIDC role (it creates those roles).
#
#   layer      code                 Terraform state (in your TF_CONFIG_S3_URI bucket)
#   bootstrap  envs/bootstrap/artifacts  <uri>/bootstrap/artifacts/terraform.tfstate
#   global     envs/global/dns           <uri>/bootstrap/global-dns/terraform.tfstate
#
#   foundation.sh apply     Apply infrastructure, before any OIDC role is assumed:
#                           bootstrap, then global. Each layer is created the first
#                           time, repaired when broken, and re-applied when its code
#                           or inputs change (changes from dev only).
#   foundation.sh destroy   Destroy shared infrastructure, after dev and prod are
#                           gone: global, then bootstrap. The exact reverse.
#
# Each layer has a completion marker under <uri>/bootstrap/. Build writes it
# last; teardown removes it before deleting anything, so a half-done teardown is
# never taken for a complete layer and the next Apply resumes from the state.
# Build and teardown share the same state, backend and inputs.
#
# Shared secret: the Google sign-in client (Secrets Manager axoview/google-oauth,
# read by every environment's Terraform). apply copies the GitHub secrets
# GOOGLE_OAUTH_CLIENT_ID / GOOGLE_OAUTH_CLIENT_SECRET into it when they are set
# and otherwise keeps whatever is stored; destroy deletes it only with
# DELETE_GOOGLE_OAUTH_SECRET=true, so a later apply can reuse it with no GitHub
# secrets at all.
#
# Needs AWS_REGION and TF_CONFIG_S3_URI (ROOT_DOMAIN unless <uri>/global.tfvars
# sets root_domain; optional ROUTE53_ZONE_ID, and DESTROY_DNS_ZONE for destroy).
# Runs from the repository root.
set -euo pipefail

CMD="${1:-apply}"
case "$CMD" in
  apply|destroy) ;;
  *) echo "::error::Usage: $0 apply|destroy"; exit 1 ;;
esac

ROOT="$PWD"
TF_RUN="$ROOT/.github/scripts/terraform/terraform-run.sh"
GH_ENV="${GITHUB_ENV:-/dev/null}"
BRANCH="${GITHUB_REF_NAME:-}"

# ---------------------------------------------------------------------------
# Locations
# ---------------------------------------------------------------------------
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
  BOOT_STATE_KEY="$BOOT_PREFIX/artifacts/terraform.tfstate"
  BOOT_MARKER_KEY="$BOOT_PREFIX/complete.json"
  GLOBAL_STATE_KEY="$BOOT_PREFIX/global-dns/terraform.tfstate"
  GLOBAL_MARKER_KEY="$BOOT_PREFIX/global-dns.complete.json"
  GLOBAL_INPUTS_KEY="$BOOT_PREFIX/global-dns.tfvars.json"
  GLOBAL_OVERRIDE_URI="${TF_CONFIG_S3_URI%/}/global.tfvars"
fi
# Where earlier versions kept the global state (prod OIDC role, state bucket).
LEGACY_GLOBAL_KEY="global/dns/terraform.tfstate"

require_config_uri() {
  if [ -z "$BOOT_URI" ]; then
    echo "::error::TF_CONFIG_S3_URI is not set. Set it to a bucket you own (e.g. s3://my-config-bucket/axoview); the foundation keeps its Terraform state and markers under <uri>/bootstrap/."
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# s3_object <bucket> <key>: 0 = present, 1 = absent, 2 = cannot read (prints why)
s3_object() {
  local err
  if err="$(aws s3api head-object --bucket "$1" --key "$2" 2>&1 >/dev/null)"; then
    return 0
  elif grep -qE '\(404\)|Not Found|NoSuchKey|NoSuchBucket' <<<"$err"; then
    return 1
  fi
  echo "$err"
  return 2
}

# The S3 backend must be told the config bucket's own region.
cfg_region() {
  if [ -z "${CFG_REGION:-}" ]; then
    CFG_REGION="$(aws s3api get-bucket-location --bucket "$CFG_BUCKET" \
      --query LocationConstraint --output text 2>/dev/null || echo "$AWS_REGION")"
    case "$CFG_REGION" in
      None|null|"") CFG_REGION="us-east-1" ;;
      EU) CFG_REGION="eu-west-1" ;;
    esac
  fi
  echo "$CFG_REGION"
}

# tf_init <state key>: init the current directory against the config bucket.
tf_init() {
  terraform init -input=false -reconfigure \
    -backend-config="bucket=$CFG_BUCKET" \
    -backend-config="key=$1" \
    -backend-config="region=$(cfg_region)" \
    -backend-config="use_lockfile=true"
}

code_hash() {   # code_hash <dir>
  find "$1" -maxdepth 1 -name '*.tf' ! -name backend_s3.tf -print0 | sort -z | xargs -0 cat
}

marker_field() {   # marker_field <key> <field>
  aws s3 cp "s3://$CFG_BUCKET/$1" - 2>/dev/null | jq -r --arg f "$2" '.[$f] // empty' 2>/dev/null || true
}

write_marker() {   # write_marker <key> <hash>
  jq -n \
    --arg completedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg gitSha "${GITHUB_SHA:-local}" \
    --arg run "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
    --arg account "$(aws sts get-caller-identity --query Account --output text)" \
    --arg region "$AWS_REGION" \
    --arg hash "$2" \
    '{completedAt: $completedAt, gitSha: $gitSha, run: $run, account: $account, region: $region, bootstrapHash: $hash}' \
    | aws s3 cp - "s3://$CFG_BUCKET/$1" --content-type application/json --only-show-errors
  echo "Wrote marker s3://$CFG_BUCKET/$1."
}

remove_marker() {   # remove_marker <key>
  aws s3api delete-object --bucket "$CFG_BUCKET" --key "$1" >/dev/null
  echo "Removed marker s3://$CFG_BUCKET/$1."
}

# check_marker <label> <key> <hash>: sets FIRST and NEED.
check_marker() {
  local rc=0 why marker_hash
  why="$(s3_object "$CFG_BUCKET" "$2")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    marker_hash="$(marker_field "$2" bootstrapHash)"
    if [ "$marker_hash" = "$3" ]; then
      echo "$1: marker matches the current code and inputs."
    else
      echo "$1: code or inputs differ from the last build (marker ${marker_hash:-has no hash})."
      NEED=true
    fi
  elif [ "$rc" -eq 1 ]; then
    echo "$1: no marker at s3://$CFG_BUCKET/$2."
    FIRST=true; NEED=true
  else
    echo "::error::Cannot read s3://$CFG_BUCKET/$2: $why"
    echo "::error::The runner role needs s3:GetObject and s3:ListBucket on $CFG_BUCKET (the axoview-runner-discovery policy grants them)."
    exit 1
  fi
}

# Foundation changes are shared by every environment, so they go through dev
# first. Other branches (main) may only build a layer the first time; they
# never re-apply older or newer code over what dev applied.
# dev_first_gate <label> <marker key>: returns 1 when this run must not apply.
dev_first_gate() {
  if [ "$BRANCH" = "dev" ] || [ "$FIRST" = "true" ]; then
    return 0
  fi
  if [ "$BROKEN" = "true" ]; then
    echo "::error::$1 is incomplete (see above). Repair it by running Apply infrastructure (target dev) from the dev branch."
    exit 1
  fi
  local sha
  sha="$(marker_field "$2" gitSha)"
  echo "::warning::$1 on $BRANCH differs from what dev applied (commit ${sha:-unknown}). Foundation changes are applied from dev; promote dev to $BRANCH to bring them in line. Continuing with what is deployed."
  return 1
}

# ---------------------------------------------------------------------------
# Layer 1: bootstrap (envs/bootstrap/artifacts)
# ---------------------------------------------------------------------------
bootstrap_inputs() {
  export TF_VAR_aws_region="$AWS_REGION"
  export TF_VAR_config_s3_uri="$TF_CONFIG_S3_URI"

  # Reuse an existing GitHub OIDC provider only when this state does not
  # manage it. If bootstrap created it, passing its ARN would flip the
  # resource's count to 0 and Terraform would delete the provider, breaking
  # every OIDC login. On destroy the same rule keeps a provider that existed
  # before bootstrap.
  if terraform state list 2>/dev/null | grep -qF 'aws_iam_openid_connect_provider.github[0]'; then
    echo "GitHub OIDC provider is managed by bootstrap; leaving it to Terraform."
    unset TF_VAR_github_oidc_provider_arn
  else
    local arn
    arn="$(aws iam list-open-id-connect-providers \
      --query "OpenIDConnectProviderList[?contains(Arn, 'token.actions.githubusercontent.com')].Arn | [0]" \
      --output text)"
    if [ -n "$arn" ] && [ "$arn" != "None" ]; then
      export TF_VAR_github_oidc_provider_arn="$arn"
    fi
  fi
}

bootstrap_init() {
  cd "$ROOT/envs/bootstrap/artifacts"
  # Generated here, not committed: running bootstrap by hand from a trusted
  # shell still works with local state.
  printf 'terraform {\n  backend "s3" {}\n}\n' > backend_s3.tf
  tf_init "$BOOT_STATE_KEY"
  bootstrap_inputs
}

BOOT_APPLIED=false

bootstrap_apply() {
  local hash
  NEED=false; FIRST=false; BROKEN=false
  hash="$(code_hash "$ROOT/envs/bootstrap/artifacts" | sha256sum | cut -d' ' -f1)"

  if [ -n "$BOOT_URI" ]; then
    check_marker "Bootstrap" "$BOOT_MARKER_KEY" "$hash"
  fi

  # SSM contract, and every GitHub role it names.
  if ! aws ssm get-parameter --name "/axoview/bootstrap/aws_region" \
       --region "$AWS_REGION" >/dev/null 2>&1; then
    echo "Bootstrap: SSM contract missing."
    BROKEN=true; NEED=true
  else
    local key arn err
    for key in terraform_dev_role_arn terraform_prod_role_arn deployer_dev_role_arn deployer_prod_role_arn; do
      arn="$(aws ssm get-parameter --name "/axoview/bootstrap/$key" \
        --region "$AWS_REGION" --query Parameter.Value --output text 2>/dev/null || true)"
      if [ -z "$arn" ] || [ "$arn" = "None" ]; then
        echo "Bootstrap: contract has no $key."
        BROKEN=true; NEED=true
        continue
      fi
      if err="$(aws iam get-role --role-name "${arn##*/}" 2>&1 >/dev/null)"; then
        echo "Role exists: ${arn##*/}"
      elif grep -q NoSuchEntity <<<"$err"; then
        echo "Bootstrap: contract names ${arn##*/}, but that role does not exist."
        BROKEN=true; NEED=true
      else
        echo "::warning::Cannot verify ${arn##*/} (runner lacks iam:GetRole); assuming it exists."
      fi
    done
  fi

  if [ "$NEED" != "true" ]; then
    echo "Bootstrap already complete."
    return 0
  fi
  require_config_uri
  dev_first_gate "Bootstrap" "$BOOT_MARKER_KEY" || return 0

  echo "Building bootstrap with the EC2 instance profile; state in s3://$CFG_BUCKET/$BOOT_STATE_KEY."

  # One-time move of state written by earlier versions.
  local account legacy_bucket legacy_key="bootstrap/artifacts/terraform.tfstate"
  account="$(aws sts get-caller-identity --query Account --output text)"
  legacy_bucket="axoview-terraform-state-$account-$AWS_REGION"
  if ! aws s3api head-object --bucket "$CFG_BUCKET" --key "$BOOT_STATE_KEY" >/dev/null 2>&1 &&
       aws s3api head-object --bucket "$legacy_bucket" --key "$legacy_key" >/dev/null 2>&1; then
    aws s3 cp "s3://$legacy_bucket/$legacy_key" "s3://$CFG_BUCKET/$BOOT_STATE_KEY" --only-show-errors
    echo "Moved existing bootstrap state from s3://$legacy_bucket/$legacy_key."
  fi

  bootstrap_init
  "$TF_RUN" plan -out=tfplan
  if ! "$TF_RUN" apply -auto-approve tfplan; then
    echo "::error::Bootstrap apply failed. Its state is saved in s3://$CFG_BUCKET/$BOOT_STATE_KEY, so re-running resumes where it stopped."
    echo "::error::Check that the EC2 role still has the bootstrap policy attached."
    exit 1
  fi
  aws ssm get-parameter --name "/axoview/bootstrap/aws_region" --region "$AWS_REGION" >/dev/null
  write_marker "$BOOT_MARKER_KEY" "$hash"
  BOOT_APPLIED=true
  cd "$ROOT"
}

bootstrap_destroy() {
  local rc=0 why
  why="$(s3_object "$CFG_BUCKET" "$BOOT_STATE_KEY")" || rc=$?
  if [ "$rc" -eq 1 ]; then
    echo "::error::No bootstrap state at s3://$CFG_BUCKET/$BOOT_STATE_KEY; Terraform cannot destroy what it does not track."
    exit 1
  elif [ "$rc" -eq 2 ]; then
    echo "::error::Cannot read s3://$CFG_BUCKET/$BOOT_STATE_KEY: $why"
    exit 1
  fi

  bootstrap_init

  local state_json
  state_json="$(terraform show -json)"
  name_of() {
    jq -r --arg a "$1" --arg k "$2" \
      '[.. | objects | select(.address? == $a) | .values[$k]] | first // empty' <<<"$state_json"
  }
  local artifact_bucket state_bucket ecr_repositories policy_arn
  artifact_bucket="$(name_of aws_s3_bucket.artifacts bucket)"
  state_bucket="$(name_of aws_s3_bucket.terraform_state bucket)"
  ecr_repositories="$(name_of aws_ecr_repository.backend name) $(name_of aws_ecr_repository.frontend name) $(name_of aws_ecr_repository.deploy name)"
  policy_arn="$(name_of aws_iam_policy.runner_discovery arn)"

  envs_must_be_empty "$state_bucket"

  remove_marker "$BOOT_MARKER_KEY"

  # Terraform cannot delete a managed policy that is still attached.
  if [ -n "$policy_arn" ] && aws iam get-policy --policy-arn "$policy_arn" >/dev/null 2>&1; then
    local kind name
    for kind in Roles Users Groups; do
      for name in $(aws iam list-entities-for-policy --policy-arn "$policy_arn" \
                      --query "Policy${kind}[].${kind%s}Name" --output text); do
        [ "$name" = "None" ] && continue
        case "$kind" in
          Roles)  aws iam detach-role-policy  --role-name  "$name" --policy-arn "$policy_arn" ;;
          Users)  aws iam detach-user-policy  --user-name  "$name" --policy-arn "$policy_arn" ;;
          Groups) aws iam detach-group-policy --group-name "$name" --policy-arn "$policy_arn" ;;
        esac
        echo "Detached $policy_arn from ${kind%s} $name."
      done
    done
  fi

  # The buckets and the ECR repositories are not force_destroy, so empty them
  # first. Published releases were guarded before this job started.
  purge_bucket "$state_bucket"
  purge_bucket "$artifact_bucket"
  local ecr_repository err ids
  for ecr_repository in $ecr_repositories; do
    if err="$(aws ecr describe-repositories --repository-names "$ecr_repository" 2>&1 >/dev/null)"; then
      while true; do
        ids="$(aws ecr list-images --repository-name "$ecr_repository" --max-items 100 --query imageIds --output json)"
        [ "$(jq 'length' <<<"$ids")" -eq 0 ] && break
        aws ecr batch-delete-image --repository-name "$ecr_repository" --image-ids "$ids" >/dev/null
      done
      echo "Emptied ECR repository $ecr_repository."
    elif ! grep -q RepositoryNotFoundException <<<"$err"; then
      echo "::error::Cannot check ECR repository $ecr_repository: $err"
      exit 1
    fi
  done

  destroy_planned "Bootstrap" bootstrap_deletes

  if aws ssm get-parameter --name /axoview/bootstrap/aws_region --region "$AWS_REGION" >/dev/null 2>&1; then
    echo "::error::SSM bootstrap contract still exists after destroy."
    exit 1
  fi
  echo "Bootstrap destroyed."
  cd "$ROOT"
}

# ---------------------------------------------------------------------------
# Layer 2: global (envs/global/dns)
# ---------------------------------------------------------------------------
# root_domain: <uri>/global.tfvars when it sets it, else the ROOT_DOMAIN
# variable. Sets DOMAIN.
global_domain() {
  local rc=0 why tmp from_file path
  DOMAIN="${ROOT_DOMAIN:-}"
  if [ -n "$BOOT_URI" ]; then
    path="${GLOBAL_OVERRIDE_URI#s3://}"
    why="$(s3_object "${path%%/*}" "${path#*/}")" || rc=$?
    if [ "$rc" -eq 0 ]; then
      tmp="$(mktemp)"
      aws s3 cp "$GLOBAL_OVERRIDE_URI" "$tmp" --only-show-errors
      from_file="$(sed -nE 's/^[[:space:]]*"?root_domain"?[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$tmp" | head -n1)"
      rm -f "$tmp"
      if [ -n "$from_file" ]; then DOMAIN="$from_file"; fi
    elif [ "$rc" -eq 2 ]; then
      echo "::error::Cannot read $GLOBAL_OVERRIDE_URI: $why"
      exit 1
    fi
  fi
  DOMAIN="${DOMAIN%.}"
  if [ -z "$DOMAIN" ]; then
    echo "::error::root_domain is not set. Set the ROOT_DOMAIN GitHub variable${BOOT_URI:+, or root_domain in $GLOBAL_OVERRIDE_URI}."
    exit 1
  fi
}

# Earlier versions kept global/dns state in the bootstrap state bucket.
migrate_global_state() {
  local state_bucket
  state_bucket="$(aws ssm get-parameter --name /axoview/bootstrap/terraform_state_bucket \
    --region "$AWS_REGION" --query Parameter.Value --output text 2>/dev/null || true)"
  LEGACY_GLOBAL_BUCKET=""
  if [ -n "$state_bucket" ] && [ "$state_bucket" != "None" ] &&
     ! aws s3api head-object --bucket "$CFG_BUCKET" --key "$GLOBAL_STATE_KEY" >/dev/null 2>&1 &&
       aws s3api head-object --bucket "$state_bucket" --key "$LEGACY_GLOBAL_KEY" >/dev/null 2>&1; then
    aws s3 cp "s3://$state_bucket/$LEGACY_GLOBAL_KEY" "s3://$CFG_BUCKET/$GLOBAL_STATE_KEY" --only-show-errors
    echo "Moved global/dns state from s3://$state_bucket/$LEGACY_GLOBAL_KEY to s3://$CFG_BUCKET/$GLOBAL_STATE_KEY."
    LEGACY_GLOBAL_BUCKET="$state_bucket"
  fi
}

# Adopt the hosted zone the domain is delegated to instead of creating a
# duplicate, and remove a duplicate an earlier run created, but only if it is
# still empty (NS and SOA only). Sets EXISTING_ZONE_ID ("" = Terraform's zone).
resolve_zone() {
  local domain="$1"
  EXISTING_ZONE_ID=""
  sorted_ns() { tr '[:upper:]' '[:lower:]' | sed 's/\.$//' | sort | tr '\n' ' '; }

  # Public hosted zones with exactly this name.
  local zones managed delegated_ns delegated="" z ns external n_external chosen why
  zones="$(aws route53 list-hosted-zones-by-name --dns-name "$domain." --output json \
    | jq -r --arg n "$domain." '.HostedZones[] | select(.Name == $n and (.Config.PrivateZone | not)) | .Id | sub("^/hostedzone/"; "")')"

  # The zone this state created, if any.
  managed="$(terraform show -json 2>/dev/null \
    | jq -r '[.values.root_module.resources[]? | select(.mode == "managed" and .type == "aws_route53_zone") | .values.zone_id][0] // empty')"

  # The zone the domain is actually delegated to, per public DNS.
  delegated_ns="$(curl -fsS --max-time 10 "https://dns.google/resolve?name=$domain&type=NS" 2>/dev/null \
    | jq -r '.Answer[]? | select(.type == 2) | .data' | sorted_ns || true)"
  for z in $zones; do
    ns="$(aws route53 get-hosted-zone --id "$z" --query 'DelegationSet.NameServers' --output text | tr '\t' '\n' | sorted_ns)"
    echo "Zone $z nameservers: $ns"
    if [ -n "$delegated_ns" ] && [ "$ns" = "$delegated_ns" ]; then delegated="$z"; fi
  done
  echo "Public delegation for $domain: ${delegated_ns:-unknown}"

  external="$(grep -vxF "${managed:-none}" <<<"$zones" | grep . || true)"
  n_external="$(grep -c . <<<"$external" || true)"

  if [ -n "${ROUTE53_ZONE_ID:-}" ]; then
    grep -qxF "$ROUTE53_ZONE_ID" <<<"$zones" || {
      echo "::error::ROUTE53_ZONE_ID $ROUTE53_ZONE_ID is not a public hosted zone named $domain."
      exit 1
    }
    chosen="$ROUTE53_ZONE_ID"; why="ROUTE53_ZONE_ID"
  elif [ -n "$delegated" ]; then
    chosen="$delegated"; why="the domain is delegated to it"
  elif [ "$n_external" -eq 1 ]; then
    chosen="$external"; why="it is the only zone Terraform did not create"
  elif [ "$n_external" -eq 0 ]; then
    chosen="$managed"; why="no other zone exists"
  else
    echo "::error::Several hosted zones are named $domain and none matches the public delegation: $(tr '\n' ' ' <<<"$external")"
    echo "::error::Set the GitHub variable ROUTE53_ZONE_ID to the one your registrar points at."
    exit 1
  fi

  if [ -z "$chosen" ] || [ "$chosen" = "$managed" ]; then
    echo "Using the Terraform-managed zone ${managed:-(to be created)} ($why)."
    if [ -n "$external" ]; then
      echo "::warning::Other hosted zones named $domain exist outside Terraform and are left untouched: $(tr '\n' ' ' <<<"$external")"
    fi
    return 0
  fi

  # Deleting a zone needs positive evidence: public DNS confirms the domain
  # points at the other zone, or the operator named it.
  if [ -n "$managed" ] && [ "$why" != "the domain is delegated to it" ] && [ "$why" != "ROUTE53_ZONE_ID" ]; then
    echo "::error::Two hosted zones are named $domain: $managed (created by Terraform) and $chosen. Public DNS did not confirm which one the domain uses."
    echo "::error::Set the GitHub variable ROUTE53_ZONE_ID to the zone your registrar points at, then re-run."
    exit 1
  fi

  echo "Adopting existing zone $chosen ($why)."
  EXISTING_ZONE_ID="$chosen"

  if [ -n "$managed" ]; then
    local records address
    records="$(aws route53 get-hosted-zone --id "$managed" --query 'HostedZone.ResourceRecordSetCount' --output text)"
    if [ "$records" -gt 2 ]; then
      echo "::error::Terraform created zone $managed, which duplicates $chosen but holds $records records. Not deleting it; move or remove its records, or set ROUTE53_ZONE_ID=$managed to keep it."
      exit 1
    fi
    address="$(terraform state list | grep -E '^aws_route53_zone\.this(\[0\])?$' | head -n1)"
    terraform state rm "$address"
    aws route53 delete-hosted-zone --id "$managed" >/dev/null
    echo "::notice::Deleted duplicate hosted zone $managed (created by Terraform, NS/SOA only). Using $chosen."
  fi
}

global_vars() {   # global_vars <domain> <existing zone id or empty>
  GLOBAL_VARS=(-var "aws_region=$AWS_REGION" -var "root_domain=$1")
  if [ -n "$2" ]; then GLOBAL_VARS+=(-var "existing_zone_id=$2"); fi
}

# The zone-ID parameter can exist in AWS without being in this state: the
# state moved (legacy key, a new TF_CONFIG_S3_URI), was lost, or an earlier
# run created the parameter but never saved state. Planning would then try to
# create it again and fail with ParameterAlreadyExists, so import it first;
# the plan that follows rewrites its value to the zone resolved above.
# Runs in envs/global/dns after tf_init and global_vars.
adopt_zone_id_parameter() {
  local name=/axoview/global/route53_zone_id address=aws_ssm_parameter.route53_zone_id err
  if terraform state list 2>/dev/null | grep -qxF "$address"; then
    return 0
  fi
  if err="$(aws ssm get-parameter --name "$name" --region "$AWS_REGION" 2>&1 >/dev/null)"; then
    echo "Global DNS: $name exists in AWS but not in the state; importing it."
    terraform import -input=false -no-color "${GLOBAL_VARS[@]}" "$address" "$name"
  elif grep -q ParameterNotFound <<<"$err"; then
    return 0
  elif grep -qi 'AccessDenied\|not authorized' <<<"$err"; then
    echo "::warning::Cannot read $name to check whether it already exists (runner lacks ssm:GetParameter on /axoview/global/*); planning without importing it."
  else
    echo "::error::Cannot check $name: $err"
    exit 1
  fi
}

global_apply() {
  local domain hash err
  NEED=false; FIRST=false; BROKEN=false
  global_domain
  domain="$DOMAIN"
  # Inputs are part of the fingerprint: a new domain or zone override is a change.
  hash="$( { code_hash "$ROOT/envs/global/dns"; printf '\nroot_domain=%s\nroute53_zone_id=%s\n' "$domain" "${ROUTE53_ZONE_ID:-}"; } \
    | sha256sum | cut -d' ' -f1)"

  if [ -n "$BOOT_URI" ]; then
    check_marker "Global DNS" "$GLOBAL_MARKER_KEY" "$hash"
  fi
  if ! err="$(aws ssm get-parameter --name /axoview/global/route53_zone_id --region "$AWS_REGION" 2>&1 >/dev/null)"; then
    if grep -q ParameterNotFound <<<"$err"; then
      echo "Global DNS: /axoview/global/route53_zone_id missing."
      BROKEN=true; NEED=true
    else
      echo "::warning::Cannot read /axoview/global/route53_zone_id (runner lacks ssm:GetParameter on /axoview/global/*); assuming it exists."
    fi
  fi

  if [ "$NEED" != "true" ]; then
    echo "Global DNS already complete."
    return 0
  fi
  require_config_uri
  dev_first_gate "Global DNS" "$GLOBAL_MARKER_KEY" || return 0

  echo "Building global DNS for $domain with the EC2 instance profile; state in s3://$CFG_BUCKET/$GLOBAL_STATE_KEY."
  migrate_global_state

  cd "$ROOT/envs/global/dns"
  tf_init "$GLOBAL_STATE_KEY"
  resolve_zone "$domain"
  global_vars "$domain" "$EXISTING_ZONE_ID"
  adopt_zone_id_parameter

  "$TF_RUN" plan -out=tfplan "${GLOBAL_VARS[@]}"
  if ! "$TF_RUN" apply -auto-approve tfplan; then
    echo "::error::Global DNS apply failed. Its state is saved in s3://$CFG_BUCKET/$GLOBAL_STATE_KEY, so re-running resumes where it stopped."
    exit 1
  fi
  aws ssm get-parameter --name /axoview/global/route53_zone_id --region "$AWS_REGION" >/dev/null

  # The inputs this build used; teardown plans with exactly these.
  jq -n --arg d "$domain" --arg z "$EXISTING_ZONE_ID" \
    '{root_domain: $d, existing_zone_id: (if $z == "" then null else $z end)}' \
    | aws s3 cp - "s3://$CFG_BUCKET/$GLOBAL_INPUTS_KEY" --content-type application/json --only-show-errors
  write_marker "$GLOBAL_MARKER_KEY" "$hash"

  if [ -n "${LEGACY_GLOBAL_BUCKET:-}" ]; then
    aws s3 rm "s3://$LEGACY_GLOBAL_BUCKET/$LEGACY_GLOBAL_KEY" --only-show-errors
    echo "Removed the old global/dns state from s3://$LEGACY_GLOBAL_BUCKET; it now lives in s3://$CFG_BUCKET/$GLOBAL_STATE_KEY."
  fi

  echo "Nameservers to set at the registrar:"
  terraform output -json name_servers | jq -r '.[]'
  cd "$ROOT"
}

global_destroy() {
  migrate_global_state
  if ! aws s3api head-object --bucket "$CFG_BUCKET" --key "$GLOBAL_STATE_KEY" >/dev/null 2>&1; then
    echo "Global DNS has no state; nothing to destroy."
    echo "FOUNDATION_ZONE=kept (global DNS was never built)" >> "$GH_ENV"
    return 0
  fi

  cd "$ROOT/envs/global/dns"
  tf_init "$GLOBAL_STATE_KEY"

  # Plan with the inputs the last build recorded.
  local domain="" zone_id="" inputs
  if inputs="$(aws s3 cp "s3://$CFG_BUCKET/$GLOBAL_INPUTS_KEY" - 2>/dev/null)"; then
    domain="$(jq -r '.root_domain // empty' <<<"$inputs")"
    zone_id="$(jq -r '.existing_zone_id // empty' <<<"$inputs")"
  fi
  if [ -z "$domain" ]; then global_domain; domain="$DOMAIN"; fi
  global_vars "$domain" "$zone_id"

  # Keep the zone by default, so the registrar nameservers keep working. A
  # zone Terraform created is dropped from the state; the next build finds it
  # (public delegation, or the only zone with that name) and adopts it with
  # resolve_zone, like any existing zone. With DESTROY_DNS_ZONE it is deleted.
  # An adopted zone was never in the state and is never deleted.
  local address managed
  address="$(terraform state list | grep -E '^aws_route53_zone\.this(\[0\])?$' | head -n1 || true)"
  managed="$(terraform show -json | jq -r '[.. | objects | select(.type? == "aws_route53_zone" and .mode? == "managed") | .values.zone_id] | first // empty')"

  remove_marker "$GLOBAL_MARKER_KEY"

  if [ -z "$address" ]; then
    echo "::notice::The hosted zone ${zone_id:-for $domain} was adopted, not created by Terraform; it is kept."
    echo "FOUNDATION_ZONE=kept (adopted ${zone_id:-zone})" >> "$GH_ENV"
  elif [ "${DESTROY_DNS_ZONE:-false}" = "true" ]; then
    # prevent_destroy guards every routine run; this run was confirmed for
    # exactly this, so lift it in this checkout only. Flip it in place:
    # removing the lifecycle block would cut into the data source's
    # postcondition block.
    sed -i 's/prevent_destroy *= *true/prevent_destroy = false/' main.tf
    if grep -q 'prevent_destroy *= *true' main.tf; then
      echo "::error::Could not lift prevent_destroy in envs/global/dns/main.tf."
      exit 1
    fi
    echo "Hosted zone $managed will be deleted."
    echo "FOUNDATION_ZONE=deleted ($managed)" >> "$GH_ENV"
  else
    terraform state rm "$address"
    echo "::notice::Kept hosted zone $managed and removed it from the Terraform state. The next Apply infrastructure adopts it."
    echo "FOUNDATION_ZONE=kept ($managed)" >> "$GH_ENV"
  fi

  if [ -n "$(terraform state list)" ]; then
    destroy_planned "Global DNS" global_deletes "${GLOBAL_VARS[@]}"
  fi
  aws s3api delete-object --bucket "$CFG_BUCKET" --key "$GLOBAL_INPUTS_KEY" >/dev/null
  echo "Global DNS destroyed."
  cd "$ROOT"
}

# ---------------------------------------------------------------------------
# Teardown helpers
# ---------------------------------------------------------------------------
# dev and prod are built on top of the foundation; tear down only once their
# states are empty (reverse of the build order).
envs_must_be_empty() {   # envs_must_be_empty <state bucket>
  local bucket="$1" key n
  if [ -z "$bucket" ] || [ "$bucket" = "None" ] || ! aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
    return 0
  fi
  for key in envs/dev envs/prod; do
    if aws s3api head-object --bucket "$bucket" --key "$key/terraform.tfstate" >/dev/null 2>&1; then
      n="$(aws s3 cp "s3://$bucket/$key/terraform.tfstate" - | jq '[.resources[]? | select(.mode == "managed")] | length')"
      if [ "$n" -gt 0 ]; then
        echo "::error::$key still has $n managed resources; destroy that environment first."
        exit 1
      fi
    fi
  done
}

purge_bucket() {   # purge_bucket <bucket>: delete every object version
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

# destroy_planned <label> <summary var> [plan args...]: deletes-only plan, then
# apply it, then require an empty state.
destroy_planned() {
  local label="$1" var="$2" changes deletes remaining
  shift 2
  "$TF_RUN" plan -destroy -out=destroy.tfplan "$@"
  terraform show -json destroy.tfplan > destroy-plan.json
  changes="$(jq '[.resource_changes[]? | select((.change.actions | index("create")) or (.change.actions | index("update")))] | length' destroy-plan.json)"
  if [ "$changes" -ne 0 ]; then
    echo "::error::$label destroy plan unexpectedly contains create/update actions."
    exit 1
  fi
  deletes="$(jq '[.resource_changes[]? | select(.change.actions | index("delete"))] | length' destroy-plan.json)"
  echo "$label: Terraform plans to delete $deletes resources."
  echo "$var=$deletes" >> "$GH_ENV"

  if ! "$TF_RUN" apply -auto-approve destroy.tfplan; then
    echo "::error::$label destroy failed. Its state is in s3://$CFG_BUCKET, so re-running resumes."
    echo "::error::Check that the EC2 role still has the bootstrap policy attached."
    exit 1
  fi
  remaining="$(terraform state list)"
  if [ -n "$remaining" ]; then
    echo "::error::$label state still lists resources:"
    echo "$remaining"
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Google sign-in client secret (not Terraform: it must be able to outlive the
# foundation, and Terraform never needs to own its value).
# ---------------------------------------------------------------------------
GOOGLE_SECRET_NAME="axoview/google-oauth"

# google_secret_state: prints present, deleted (scheduled for deletion) or absent.
google_secret_state() {
  local out
  if out="$(aws secretsmanager describe-secret --secret-id "$GOOGLE_SECRET_NAME" \
      --region "$AWS_REGION" --query DeletedDate --output text 2>&1)"; then
    if [ -n "$out" ] && [ "$out" != "None" ]; then echo deleted; else echo present; fi
  elif grep -q ResourceNotFoundException <<<"$out"; then
    echo absent
  else
    echo "::error::Cannot read Secrets Manager secret $GOOGLE_SECRET_NAME: $(tr '\n' ' ' <<<"$out")" >&2
    return 1
  fi
}

sync_google_oauth_secret() {
  local id="${GOOGLE_OAUTH_CLIENT_ID:-}" secret="${GOOGLE_OAUTH_CLIENT_SECRET:-}" state file current
  state="$(google_secret_state)"

  if [ -z "$id" ] && [ -z "$secret" ]; then
    case "$state" in
      present) echo "Google sign-in: no GitHub secrets set; keeping the stored $GOOGLE_SECRET_NAME." ;;
      deleted) echo "::warning::Secrets Manager secret $GOOGLE_SECRET_NAME is scheduled for deletion, so Google sign-in turns off. Set GOOGLE_OAUTH_CLIENT_ID and GOOGLE_OAUTH_CLIENT_SECRET to restore it." ;;
      *) echo "Google sign-in: off (no GOOGLE_OAUTH_CLIENT_ID / GOOGLE_OAUTH_CLIENT_SECRET and no stored $GOOGLE_SECRET_NAME)." ;;
    esac
    return 0
  fi
  if [ -z "$id" ] || [ -z "$secret" ]; then
    echo "::error::Set both GitHub secrets GOOGLE_OAUTH_CLIENT_ID and GOOGLE_OAUTH_CLIENT_SECRET, or neither."
    exit 1
  fi
  case "$id" in
    *.apps.googleusercontent.com) ;;
    *) echo "::error::GOOGLE_OAUTH_CLIENT_ID should end in .apps.googleusercontent.com (a Google Cloud OAuth client of type Web application)."; exit 1 ;;
  esac

  # The value goes through a private file, never a command-line argument.
  file="$(mktemp)"
  # shellcheck disable=SC2064  # expand now: $file is local to this function
  trap "rm -f '$file'" EXIT
  chmod 600 "$file"
  jq -n --arg id "$id" --arg secret "$secret" '{client_id: $id, client_secret: $secret}' > "$file"

  if [ "$state" = "deleted" ]; then
    aws secretsmanager restore-secret --secret-id "$GOOGLE_SECRET_NAME" --region "$AWS_REGION" >/dev/null
    state=present
  fi
  if [ "$state" = "absent" ]; then
    aws secretsmanager create-secret --name "$GOOGLE_SECRET_NAME" --region "$AWS_REGION" \
      --description "Google OAuth client for Axoview sign-in (Cognito). Written by Apply infrastructure from GitHub secrets." \
      --tags Key=project,Value=axoview --secret-string "file://$file" >/dev/null
    echo "Google sign-in: stored the GitHub secrets in $GOOGLE_SECRET_NAME."
  else
    current="$(aws secretsmanager get-secret-value --secret-id "$GOOGLE_SECRET_NAME" --region "$AWS_REGION" \
      --query SecretString --output text 2>/dev/null || true)"
    if [ "$(jq -cS . <<<"$current" 2>/dev/null)" = "$(jq -cS . "$file")" ]; then
      echo "Google sign-in: $GOOGLE_SECRET_NAME already matches the GitHub secrets."
    else
      aws secretsmanager put-secret-value --secret-id "$GOOGLE_SECRET_NAME" --region "$AWS_REGION" \
        --secret-string "file://$file" >/dev/null
      echo "Google sign-in: updated $GOOGLE_SECRET_NAME from the GitHub secrets."
    fi
  fi
  rm -f "$file"
  trap - EXIT
}

delete_google_oauth_secret() {
  if [ "${DELETE_GOOGLE_OAUTH_SECRET:-false}" != "true" ]; then
    if [ "$(google_secret_state)" = "present" ]; then
      echo "Keeping $GOOGLE_SECRET_NAME: the next Apply infrastructure reuses it, with or without GitHub secrets."
    fi
    return 0
  fi
  if [ "$(google_secret_state)" = "absent" ]; then
    echo "$GOOGLE_SECRET_NAME does not exist; nothing to delete."
    return 0
  fi
  # Without a recovery window, so the next apply can create the name again.
  aws secretsmanager delete-secret --secret-id "$GOOGLE_SECRET_NAME" --region "$AWS_REGION" \
    --force-delete-without-recovery >/dev/null
  echo "Deleted $GOOGLE_SECRET_NAME. Google sign-in comes back once GOOGLE_OAUTH_CLIENT_ID and GOOGLE_OAUTH_CLIENT_SECRET are set and Apply infrastructure runs."
}

# ---------------------------------------------------------------------------
# Main: build bootstrap -> global; destroy global -> bootstrap.
# ---------------------------------------------------------------------------
if [ "$CMD" = "apply" ]; then
  bootstrap_apply
  global_apply
  sync_google_oauth_secret
  if [ "$BOOT_APPLIED" = "true" ]; then
    # Roles and trust policies created just now take a short while to reach
    # STS; assuming them immediately fails with "Not authorized to perform
    # sts:AssumeRoleWithWebIdentity".
    echo "Waiting 60s for new IAM roles to propagate to STS."
    sleep 60
  fi
else
  require_config_uri
  envs_must_be_empty "$(aws ssm get-parameter --name /axoview/bootstrap/terraform_state_bucket \
    --region "$AWS_REGION" --query Parameter.Value --output text 2>/dev/null || true)"
  # First, while the runner-discovery policy (which allows it) still exists.
  delete_google_oauth_secret
  global_destroy
  bootstrap_destroy
  echo "Foundation destroyed. Rebuild with Apply infrastructure; the foundation is built again automatically."
fi
