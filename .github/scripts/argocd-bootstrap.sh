#!/usr/bin/env bash
# Make an environment's cluster deploy itself. Runs as the last job of Apply
# infrastructure (dev or prod), with the deployer role's cluster access, and is
# safe to repeat: each part changes only what differs. No keys are involved.
#
#   1. axoview namespace and two ConfigMaps built from the Terraform SSM outputs
#      the job loaded: axoview-runtime-config (API) and axoview-frontend-config
#      (frontend publish Job). Not in the deploy bundle: Cognito IDs and bucket
#      names change whenever the environment is rebuilt. The API pods restart
#      when their config changes.
#   2. Argo CD (Helm chart pinned below, values in deploy/k8s/argocd/values.yaml).
#   3. Registry access for Argo CD: a CronJob that mints a 12-hour ECR token
#      through EKS Pod Identity (role <project>-<env>-argocd-ecr) every 6 hours
#      and writes it into Argo CD's repository Secret. Nothing long-lived is
#      stored; the token only reads the axoview-deploy repository.
#   4. dev only: Argo CD Image Updater (ECR read through Pod Identity). It
#      watches ECR for new Axoview release images (dev-<sha> / master-<sha>) and
#      sets them on the dev Application itself (write-back method `argocd`), so
#      it needs no Git access. Prod never updates itself.
#   5. AWS-native observability (CloudWatch Container Insights logs/metrics and
#      one CloudWatch dashboard per cluster).
#   6. The axoview Application: OCI bundle <registry>/<deploy repo>, tag <env>,
#      path overlays/<env> (published by publish-deploy-bundle.sh). Prod's is
#      created once overlays/prod is pinned, so it never deploys placeholders.
#
# Destroy safety: Argo CD, Image Updater, the CronJob and the Application live
# only inside the cluster and are not in Terraform state. The Application has no
# resources-finalizer, so nothing waits on the Argo CD controller while the
# cluster is deleted, and check-k8s-manifests.sh keeps AWS-creating objects out
# of what it syncs.
#
# Needs kubectl (configured), helm, jq, aws, python3 and these variables:
#   ENV_NAME, AWS_REGION, ECR_REPOSITORY, ECR_FRONTEND_REPOSITORY,
#   ECR_DEPLOY_REPOSITORY, PUBLIC_BASE_URL, DATA_BUCKET, DYNAMODB_TABLE,
#   COGNITO_USER_POOL_ID, COGNITO_CLIENT_ID, COGNITO_ISSUER, FRONTEND_BUCKET,
#   CLOUDFRONT_DISTRIBUTION_ID, EKS_CLUSTER_NAME, API_TARGET_GROUP_ARN, VPC_ID;
#   COGNITO_DOMAIN while ACCOUNTS is on.
#   API_CANARY_IMAGE, API_CANARY_WEIGHT, API_CANARY_TARGET_GROUP_ARN (optional):
#   the API canary, section 2c.
#   COGNITO_IDENTITY_PROVIDERS (optional, e.g. COGNITO,Google): the sign-in
#   methods on the app client; the app shows one button per provider.
#   COGNITO_MOBILE_CLIENT_ID, COGNITO_MOBILE_REDIRECT_URI (optional): the
#   mobile app's Cognito client (docs/mobile-app.md).
#   ACCOUNTS (optional): on = Cognito sign-in and cloud workspaces (the API runs
#   with AUTH_MODE=cognito and S3/DynamoDB storage, and serves the realtime sync
#   stream); off = no sign-in, no server storage. Default: on in both
#   environments (repository variables DEV_ACCOUNTS / PROD_ACCOUNTS override).
#   Axoview builds before master-6987277 have no Cognito support and reject
#   AUTH_MODE=cognito: set ACCOUNTS off before rolling an environment back to one.
set -euo pipefail
# An unexpected failure used to end the job with only "exit code 1": name the
# file (this script or a bootstrap/ stage), line and command, since this job's
# logs are often the hardest thing to read.
trap 'echo "::error title=argocd-bootstrap.sh::Failed at ${BASH_SOURCE[0]##*/}:$LINENO: $BASH_COMMAND"' ERR

ARGOCD_CHART_VERSION="10.10.5"          # Argo CD v3.5.5
IMAGE_UPDATER_CHART_VERSION="1.3.2"     # Argo CD Image Updater v1.3.1
AWS_CLI_IMAGE="public.ecr.aws/aws-cli/aws-cli:2.38.0"
CURL_IMAGE="curlimages/curl:8.23.0"
HELM_REPO=https://argoproj.github.io/argo-helm
LB_CONTROLLER_CHART_VERSION="3.6.0"     # AWS Load Balancer Controller v3.6.0
EKS_HELM_REPO=https://aws.github.io/eks-charts
ARGOCD_NS=argocd
APP_NS=axoview
REPO_SECRET=axoview-deploy-repo
ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

required=(ENV_NAME AWS_REGION ECR_REPOSITORY ECR_FRONTEND_REPOSITORY ECR_DEPLOY_REPOSITORY
          PUBLIC_BASE_URL DATA_BUCKET DYNAMODB_TABLE COGNITO_USER_POOL_ID COGNITO_CLIENT_ID
          COGNITO_ISSUER FRONTEND_BUCKET CLOUDFRONT_DISTRIBUTION_ID EKS_CLUSTER_NAME
          API_TARGET_GROUP_ARN VPC_ID)
for name in "${required[@]}"; do
  [ -n "${!name:-}" ] || { echo "::error::argocd-bootstrap.sh: $name is not set."; exit 1; }
done
case "$ENV_NAME" in dev|prod) ;; *) echo "::error::Unknown environment '$ENV_NAME'."; exit 1 ;; esac

[ -n "${ACCOUNTS:-}" ] || ACCOUNTS=on
case "$(tr '[:upper:]' '[:lower:]' <<<"$ACCOUNTS")" in
  on|true) ACCOUNTS=on ;;
  off|false) ACCOUNTS=off ;;
  *) echo "::error::ACCOUNTS must be on or off. Got: $ACCOUNTS"; exit 1 ;;
esac
if [ "$ACCOUNTS" = on ]; then
  [ -n "${COGNITO_DOMAIN:-}" ] || { echo "::error::argocd-bootstrap.sh: COGNITO_DOMAIN is not set (needed while ACCOUNTS is on)."; exit 1; }
  ACCOUNT_SETTINGS=(
    --from-literal=AUTH_MODE=cognito
    --from-literal=COGNITO_DOMAIN="$COGNITO_DOMAIN"
    --from-literal=COGNITO_IDENTITY_PROVIDERS="${COGNITO_IDENTITY_PROVIDERS:-COGNITO}"
    --from-literal=ENABLE_SERVER_STORAGE=true
    --from-literal=STORAGE_ADAPTER=aws
  )
  # Mobile app sign-in (docs/mobile-app.md): the API also accepts this
  # client's tokens and publishes it in /api/config.
  if [ -n "${COGNITO_MOBILE_CLIENT_ID:-}" ] && [ -n "${COGNITO_MOBILE_REDIRECT_URI:-}" ]; then
    ACCOUNT_SETTINGS+=(
      --from-literal=COGNITO_MOBILE_CLIENT_ID="$COGNITO_MOBILE_CLIENT_ID"
      --from-literal=COGNITO_MOBILE_REDIRECT_URI="$COGNITO_MOBILE_REDIRECT_URI"
    )
  fi
else
  ACCOUNT_SETTINGS=()
fi
echo "Accounts (Cognito sign-in, cloud workspaces) in $ENV_NAME: $ACCOUNTS"

# AI assistant (Axoview's chat widget; docs/ai/README.md). off: hidden; on:
# signed-in users; guests: everyone, also without an account (dev only until
# guest rate limits and a budget exist). Unset = on for dev, off for prod.
# Every flag is written explicitly; only chat (and guest) can be true here.
# Diagram context, MCP, RAG and agent writes stay false until their stage ships.
if [ -z "${AI_ASSISTANT:-}" ]; then
  if [ "$ENV_NAME" = dev ]; then AI_ASSISTANT=on; else AI_ASSISTANT=off; fi
fi
AI_CHAT=false
AI_GUEST=false
case "$(tr '[:upper:]' '[:lower:]' <<<"$AI_ASSISTANT")" in
  on|true) AI_ASSISTANT=on; AI_CHAT=true ;;
  guests) AI_ASSISTANT=guests; AI_CHAT=true; AI_GUEST=true ;;
  off|false) AI_ASSISTANT=off ;;
  *) echo "::error::AI_ASSISTANT must be on, guests or off. Got: $AI_ASSISTANT"; exit 1 ;;
esac
if [ "$AI_ASSISTANT" = guests ] && [ "$ENV_NAME" = prod ]; then
  echo "::error::AI_ASSISTANT=guests is not allowed in prod yet: guest access needs rate limits, a budget and an emergency shutoff first (docs/ai/README.md). Use on or off."
  exit 1
fi
if [ "$AI_ASSISTANT" = on ] && [ "$ACCOUNTS" = off ]; then
  echo "::warning title=AI assistant::AI_ASSISTANT is on but accounts are off in $ENV_NAME, so nobody is signed in and the assistant stays hidden."
fi
AI_SETTINGS=(
  --from-literal=AI_CHAT_ENABLED="$AI_CHAT"
  --from-literal=AI_GUEST_ENABLED="$AI_GUEST"
  --from-literal=AI_DIAGRAM_CONTEXT_ENABLED=false
  --from-literal=AI_MCP_ENABLED=false
  --from-literal=AI_RAG_ENABLED=false
  --from-literal=AI_AGENT_WRITE_ENABLED=false
)
# Live answers from Bedrock Nova (Axoview phase 2) need the model and the
# guardrail, which exist only when Terraform's ai_nova_enabled is on
# (modules/environment/ai.tf, loaded from SSM). Without them the API reports
# liveChat false and the assistant keeps its mock preview.
AI_MODE=preview
if [ "$AI_CHAT" = true ] && [ -n "${AI_BEDROCK_MODEL_ID:-}" ] && [ -n "${AI_GUARDRAIL_ID:-}" ] && [ -n "${AI_GUARDRAIL_VERSION:-}" ]; then
  AI_SETTINGS+=(
    --from-literal=AI_BEDROCK_MODEL_ID="$AI_BEDROCK_MODEL_ID"
    --from-literal=AI_GUARDRAIL_ID="$AI_GUARDRAIL_ID"
    --from-literal=AI_GUARDRAIL_VERSION="$AI_GUARDRAIL_VERSION"
  )
  AI_MODE="live Nova chat ($AI_BEDROCK_MODEL_ID, guardrail $AI_GUARDRAIL_ID v$AI_GUARDRAIL_VERSION)"
elif [ "$AI_CHAT" = true ]; then
  AI_MODE="mock preview (ai_nova_enabled is off for $ENV_NAME)"
fi
if [ "$AI_ASSISTANT" = off ]; then
  echo "AI assistant in $ENV_NAME: off"
else
  echo "AI assistant in $ENV_NAME: $AI_ASSISTANT, $AI_MODE"
fi

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
BUNDLE_URL="oci://$REGISTRY/$ECR_DEPLOY_REPOSITORY"
OVERLAY="overlays/$ENV_NAME"
python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# apply_configmap_if_changed <name> <desired-json>: applies a ConfigMap only when
# its data differs. Returns 0 when it changed something.
apply_configmap_if_changed() {
  local live
  live="$(kubectl -n "$APP_NS" get configmap "$1" -o json 2>/dev/null | jq -S '.data' || echo null)"
  if [ "$(jq -S '.data' <<<"$2")" = "$live" ]; then
    echo "ConfigMap $1 unchanged."
    return 1
  fi
  kubectl apply -f - <<<"$2" >/dev/null
  echo "ConfigMap $1 updated from SSM."
}

# helm_ensure <release> <chart> <version> <values-file>...: install or upgrade
# (from $HELM_REPO into $ARGOCD_NS unless HELM_ENSURE_REPO / HELM_ENSURE_NS are set)
# only when the chart version or the merged values differ from what is deployed.
helm_ensure() {
  local release="$1" chart="$2" version="$3"; shift 3
  local want live_release live_chart live_status live_values args=()
  want="$(python3 - "$@" <<'PY'
import json, sys, yaml
def merge(a, b):
    for k, v in b.items():
        a[k] = merge(a.get(k, {}), v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a
out = {}
for f in sys.argv[1:]:
    out = merge(out, yaml.safe_load(open(f)) or {})
print(json.dumps(out))
PY
)"
  want="$(jq -S . <<<"$want")"
  live_release="$(helm list -n "${HELM_ENSURE_NS:-$ARGOCD_NS}" --filter "^$release\$" -o json 2>/dev/null | jq -c '.[0] // empty' || true)"
  [ -n "$live_release" ] || live_release='{}'
  live_chart="$(jq -r '.chart // empty' <<<"$live_release")"
  live_status="$(jq -r '.status // empty' <<<"$live_release")"
  live_values="$(helm get values "$release" -n "${HELM_ENSURE_NS:-$ARGOCD_NS}" -o json 2>/dev/null | jq -S . || echo null)"

  if [ "$live_chart" = "$chart-$version" ] && [ "$live_status" = deployed ] && [ "$live_values" = "$want" ]; then
    echo "$release: $chart $version already installed with the current values."
    return 0
  fi
  case "$live_status" in
    ""|deployed|failed) ;;
    *) echo "::error::Helm release $release is '$live_status' (an earlier install was interrupted). Run 'helm rollback $release -n ${HELM_ENSURE_NS:-$ARGOCD_NS}' or uninstall it, then re-run."; exit 1 ;;
  esac
  for f in "$@"; do args+=(--values "$f"); done
  echo "$release: installing $chart $version (was: ${live_chart:-not installed}, ${live_status:-n/a})."
  helm upgrade --install "$release" "$chart" --repo "${HELM_ENSURE_REPO:-$HELM_REPO}" --version "$version" \
    --namespace "${HELM_ENSURE_NS:-$ARGOCD_NS}" --create-namespace "${args[@]}" --wait --timeout 10m
}

# annotate <title> <text>: one workflow annotation holding several lines (the
# run's annotations stay readable when its logs are not).
annotate() {
  printf '::warning title=%s::%s\n' "$1" "$(python3 -c 'import sys; s = sys.stdin.read().strip()[:3500] or "(nothing)"; print(s.replace("%", "%25").replace("\r", "").replace("\n", "%0A"))')"
}

# --- Stages ----------------------------------------------------------------------
# One file per stage in bootstrap/, sourced in this order into this shell, so they
# share its variables, helpers and traps. A stage may end the run early with
# `exit` (60-application.sh does in prod until overlays/prod is pinned).
# Listed rather than globbed so `shellcheck -x` checks them as one program.
STAGE_DIR="$(cd "$(dirname "$0")" && pwd)/bootstrap"
# shellcheck source=bootstrap/10-config.sh
. "$STAGE_DIR/10-config.sh"
# shellcheck source=bootstrap/20-argocd.sh
. "$STAGE_DIR/20-argocd.sh"
# shellcheck source=bootstrap/21-alb-targets.sh
. "$STAGE_DIR/21-alb-targets.sh"
# shellcheck source=bootstrap/22-api-canary.sh
. "$STAGE_DIR/22-api-canary.sh"
# shellcheck source=bootstrap/30-registry-access.sh
. "$STAGE_DIR/30-registry-access.sh"
# shellcheck source=bootstrap/40-image-updater.sh
. "$STAGE_DIR/40-image-updater.sh"
# shellcheck source=bootstrap/60-application.sh
. "$STAGE_DIR/60-application.sh"
# shellcheck source=bootstrap/70-wait-for-sync.sh
. "$STAGE_DIR/70-wait-for-sync.sh"
