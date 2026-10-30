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
# line and command, since this job's logs are often the hardest thing to read.
trap 'echo "::error title=argocd-bootstrap.sh::Failed at line $LINENO: $BASH_COMMAND"' ERR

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

# --- 1. Namespace and config from SSM ---------------------------------------
kubectl create namespace "$APP_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# New API pods count as Ready only once the ALB sees them healthy (readiness
# gate injected by the AWS Load Balancer Controller), so a rolling update never
# removes old pods before the new ones take traffic.
kubectl label namespace "$APP_NS" elbv2.k8s.aws/pod-readiness-gate-inject=enabled --overwrite >/dev/null

RUNTIME_CHANGED=false
if apply_configmap_if_changed axoview-runtime-config "$(kubectl -n "$APP_NS" create configmap axoview-runtime-config \
    --from-literal=PUBLIC_BASE_URL="$PUBLIC_BASE_URL" \
    --from-literal=AXOVIEW_DATA_BUCKET="$DATA_BUCKET" \
    --from-literal=AXOVIEW_DYNAMODB_TABLE="$DYNAMODB_TABLE" \
    --from-literal=COGNITO_USER_POOL_ID="$COGNITO_USER_POOL_ID" \
    --from-literal=COGNITO_CLIENT_ID="$COGNITO_CLIENT_ID" \
    --from-literal=COGNITO_ISSUER="$COGNITO_ISSUER" \
    --from-literal=AWS_REGION="$AWS_REGION" \
    ${ACCOUNT_SETTINGS[@]+"${ACCOUNT_SETTINGS[@]}"} \
    ${AI_SETTINGS[@]+"${AI_SETTINGS[@]}"} \
    --dry-run=client -o json)"; then
  RUNTIME_CHANGED=true
fi
apply_configmap_if_changed axoview-frontend-config "$(kubectl -n "$APP_NS" create configmap axoview-frontend-config \
    --from-literal=AWS_REGION="$AWS_REGION" \
    --from-literal=AWS_DEFAULT_REGION="$AWS_REGION" \
    --from-literal=FRONTEND_BUCKET="$FRONTEND_BUCKET" \
    --from-literal=CLOUDFRONT_DISTRIBUTION_ID="$CLOUDFRONT_DISTRIBUTION_ID" \
    --dry-run=client -o json)" || true

# --- 2. Argo CD -----------------------------------------------------------------
helm_ensure argocd argo-cd "$ARGOCD_CHART_VERSION" "$ROOT/deploy/k8s/argocd/values.yaml"

# --- 2b. ALB targets: AWS Load Balancer Controller + TargetGroupBinding -------
# The ALB (Terraform, edge.tf) sends each request to the API pod with the fewest
# requests in flight; this keeps the pod IPs registered in its target group.
# Only TargetGroupBinding is used: no IngressClass, no Service webhook, no
# backend security group, and IAM allows only (de)registering targets.
cat > "$tmp/lb-controller-cluster.yaml" <<EOF
clusterName: $EKS_CLUSTER_NAME
region: $AWS_REGION
vpcId: $VPC_ID
EOF
HELM_ENSURE_REPO="$EKS_HELM_REPO" HELM_ENSURE_NS=kube-system \
  helm_ensure aws-load-balancer-controller aws-load-balancer-controller "$LB_CONTROLLER_CHART_VERSION" \
  "$ROOT/deploy/k8s/argocd/lb-controller-values.yaml" "$tmp/lb-controller-cluster.yaml"

# Created here, not in Git: the target group ARN changes on every rebuild. The
# ARN of an existing binding cannot change, so a different one is recreated.
LIVE_TG="$(kubectl -n "$APP_NS" get targetgroupbinding axoview-api -o jsonpath='{.spec.targetGroupARN}' 2>/dev/null || true)"
TGB_NEW=false
if [ -z "$LIVE_TG" ]; then
  TGB_NEW=true
elif [ "$LIVE_TG" != "$API_TARGET_GROUP_ARN" ]; then
  kubectl -n "$APP_NS" delete targetgroupbinding axoview-api --wait=true
  TGB_NEW=true
fi
kubectl apply -f - >/dev/null <<EOF
apiVersion: elbv2.k8s.aws/v1beta1
kind: TargetGroupBinding
metadata:
  name: axoview-api
  namespace: $APP_NS
spec:
  serviceRef:
    name: axoview-api
    port: 80
  targetGroupARN: $API_TARGET_GROUP_ARN
  targetType: ip
EOF
echo "TargetGroupBinding axoview-api -> ${API_TARGET_GROUP_ARN##*/} (API pods as ALB targets)."

# annotate <title> <text>: one workflow annotation holding several lines (the
# run's annotations stay readable when its logs are not).
annotate() {
  printf '::warning title=%s::%s\n' "$1" "$(python3 -c 'import sys; s = sys.stdin.read().strip()[:3500] or "(nothing)"; print(s.replace("%", "%25").replace("\r", "").replace("\n", "%0A"))')"
}

# alb_target_diagnostics <deployment> <target group ARN>: what blocks the
# Deployment's pods (label app=<deployment>, binding <deployment>) from turning
# healthy in the ALB target group.
alb_target_diagnostics() {
  local app="${1:-axoview-api}" tg="${2:-$API_TARGET_GROUP_ARN}" pods ips
  pods="$(kubectl -n "$APP_NS" get pods -l "app=$app" -o json 2>/dev/null || echo '{"items":[]}')"
  jq -r '.items[] | "\(.metadata.name) ip=\(.status.podIP // "-") node=\(.spec.nodeName // "-") phase=\(.status.phase) gate=\([.spec.readinessGates[]?.conditionType] | join(",") | if . == "" then "none" else . end) \([.status.conditions[]? | "\(.type)=\(.status)\(if .reason then "(\(.reason))" else "" end)"] | join(" ")) \([.status.containerStatuses[]? | .state.waiting.reason // empty] | join(","))"' <<<"$pods" \
    | annotate "Pods of $app"
  kubectl -n "$APP_NS" get events --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -12 | annotate "Warning events in $APP_NS"
  kubectl -n "$APP_NS" get targetgroupbinding "$app" -o json 2>&1 | jq -c '{status, conditions: .status.conditions}' 2>&1 | annotate "TargetGroupBinding $app"
  aws elbv2 describe-target-health --region "$AWS_REGION" --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id, Target.Port, TargetHealth.State, TargetHealth.Reason, TargetHealth.Description]' \
    --output text 2>&1 | annotate "ALB target health (${tg##*/})"
  ips="$(jq -r '[.items[].status.podIP // empty] | join(",")' <<<"$pods")"
  if [ -n "$ips" ]; then
    aws ec2 describe-network-interfaces --region "$AWS_REGION" --filters "Name=addresses.private-ip-address,Values=$ips" \
      --query 'NetworkInterfaces[].[NetworkInterfaceId, join(`,`, Groups[].GroupId)]' --output text 2>&1 \
      | annotate "Security groups on the network interfaces of $app"
  fi
  kubectl -n kube-system logs -l app.kubernetes.io/name=aws-load-balancer-controller --prefix --tail=300 2>&1 \
    | grep -iE 'error|denied|fail|unauthori' | tail -8 | cut -c1-400 | annotate "AWS Load Balancer Controller errors"
  { kubectl get nodes -o wide 2>&1; kubectl describe nodes 2>/dev/null | grep -E '^Name:|^  (cpu|memory|pods) ' ; } | annotate "Nodes"
}

# The binding makes the ALB send traffic only to pods it registers, and an API
# pod is Ready only once healthy there (readiness gate). Pods created before the
# binding have no gate: restart once so every API pod has it. A rerun after a
# failed wait restarts again only when the last restart has finished. Then
# wait: the rollout completes only when the new pods are healthy in the target
# group, so traffic is flowing when this ends.
ALB_ROLLOUT_FAILED=false
if kubectl -n "$APP_NS" get deployment axoview-api >/dev/null 2>&1; then
  GATELESS="$(kubectl -n "$APP_NS" get pods -l app=axoview-api -o json \
    | jq '[.items[] | select(.metadata.deletionTimestamp == null) | select([.spec.readinessGates[]?.conditionType] | index("target-health.elbv2.k8s.aws/axoview-api") | not)] | length')"
  ROLLED_OUT="$(kubectl -n "$APP_NS" get deployment axoview-api -o json \
    | jq -r 'if (.status.observedGeneration == .metadata.generation) and ((.status.updatedReplicas // 0) == (.spec.replicas // 0)) then "yes" else "no" end')"
  if [ "$TGB_NEW" = true ] || { [ "$GATELESS" -gt 0 ] && [ "$ROLLED_OUT" = yes ]; }; then
    echo "Restarting the API so its pods carry the ALB readiness gate ($GATELESS without it)."
    kubectl -n "$APP_NS" rollout restart deployment/axoview-api
  fi
  if ! kubectl -n "$APP_NS" rollout status deployment/axoview-api --timeout=10m; then
    echo "::error::API pods did not become healthy in the ALB target group ${API_TARGET_GROUP_ARN##*/} within 10 minutes. The warnings below say why; the rest of this setup still runs."
    alb_target_diagnostics
    ALB_ROLLOUT_FAILED=true
  fi
fi

# --- 2c. API canary (docs/breaking-changes.md) ---------------------------------
# One pod of another API release next to the stable ones, registered in the
# canary target group; the listener's api_canary_weight (Terraform, set by the
# Apply infrastructure input) decides how much /api traffic it gets.
#   API_CANARY_IMAGE set     deploy or replace the canary with that backend tag
#                            (the apply job only allows this at weight 0)
#   unset, weight above 0    keep the canary as it is
#   unset, weight 0          remove the canary
# Follow-latest mode (CANARY_FOLLOW_LATEST=true, prod): the canary always runs.
# Here it keeps the release it serves, or starts on the newest master build;
# the Prod canary workflow (prod-canary.sh) moves it to each new build, and
# its weight is the stored setting Terraform reads (canary.tf), not removed
# at 0.
# Created here from the live stable Deployment, so the canary runs the same pod
# spec, config and ServiceAccount with only the image changed. Not in Git and
# without Argo CD's tracking metadata, so Argo CD neither syncs nor prunes it.
CANARY=axoview-api-canary
CANARY_WEIGHT="${API_CANARY_WEIGHT:-0}"
CANARY_TAG="${API_CANARY_IMAGE:-}"
CANARY_FAILED=false
CANARY_FOLLOW="${CANARY_FOLLOW_LATEST:-false}"
canary_exists() { kubectl -n "$APP_NS" get deployment "$CANARY" >/dev/null 2>&1; }
# shellcheck source=canary-lib.sh
. "$ROOT/.github/scripts/canary-lib.sh"

if [ "$CANARY_FOLLOW" = true ]; then
  CANARY_TAG="$(canary_current_tag)"
  [ -n "$CANARY_TAG" ] || CANARY_TAG="$(newest_master_tag "$ECR_REPOSITORY")"
  if [ -z "$CANARY_TAG" ]; then
    echo "::warning title=Canary::Follow-latest is on, but $ECR_REPOSITORY has no master-<sha> release yet; the canary starts with the first one."
  elif ! stable_api_exists; then
    # A fresh cluster: Argo CD creates the stable API after this step (section
    # 6). The Prod canary workflow creates the canary once the stable API runs.
    echo "::notice title=Canary::The stable API is not deployed yet (new cluster); the Prod canary workflow creates the canary once it runs."
    CANARY_TAG=""
  fi
fi

if [ -n "$CANARY_TAG" ]; then
  [ -n "${API_CANARY_TARGET_GROUP_ARN:-}" ] || { echo "::error::API_CANARY_TARGET_GROUP_ARN is not set: apply Terraform with the canary target group first."; exit 1; }
  stable_api_exists || { echo "::error::No stable axoview-api Deployment to copy the canary from."; exit 1; }
  if ! image_tag_exists "$ECR_REPOSITORY" "$CANARY_TAG"; then
    echo "::error::$ECR_REPOSITORY:$CANARY_TAG is not in ECR. Build it with Push images to ECR in the Axoview repository."
    exit 1
  fi
  if canary_deploy "$CANARY_TAG"; then
    if [ "$CANARY_FOLLOW" = true ]; then
      canary_param_set "$ENV_NAME" image "$CANARY_TAG"
      echo "::notice title=API canary ready::Follow-latest canary serves $CANARY_TAG at the stored weight ($(canary_param "$ENV_NAME" weight)%)."
    else
      echo "::notice title=API canary ready::$CANARY_TAG is healthy in the canary target group with 0% of /api. Raise api_canary_weight in the next Apply infrastructure run."
    fi
  else
    echo "::error::The canary ($CANARY_TAG) did not become healthy in the ALB canary target group within 10 minutes. It gets no traffic at weight 0; the warnings below say why."
    alb_target_diagnostics "$CANARY" "$API_CANARY_TARGET_GROUP_ARN"
    CANARY_FAILED=true
  fi
elif [ "$CANARY_FOLLOW" = true ]; then
  : # no release yet (warned above); never removed in follow-latest mode
elif [ "$CANARY_WEIGHT" -gt 0 ]; then
  if canary_exists; then
    echo "Canary $CANARY kept: $(kubectl -n "$APP_NS" get deployment "$CANARY" -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}') takes $CANARY_WEIGHT% of /api."
  else
    echo "::error::api_canary_weight is $CANARY_WEIGHT but there is no canary Deployment. Run with api_canary_image and weight 0 first."
    CANARY_FAILED=true
  fi
elif canary_exists || kubectl -n "$APP_NS" get targetgroupbinding "$CANARY" >/dev/null 2>&1; then
  # Weight 0 is already applied (the apply job runs first), so nothing is sent
  # to the canary. Deleting the binding deregisters its pod from the ALB.
  kubectl -n "$APP_NS" delete targetgroupbinding "$CANARY" --ignore-not-found --wait=true
  kubectl -n "$APP_NS" delete deployment "$CANARY" --ignore-not-found
  kubectl -n "$APP_NS" delete service "$CANARY" --ignore-not-found
  echo "::notice title=API canary removed::All /api traffic goes to the stable axoview-api pods."
fi

# --- 3. Registry access: ECR token minted in the cluster ------------------------
# Repository Secret for the bundle. Created once with an empty password; the
# CronJob below fills it. Re-runs leave the current token alone.
if ! kubectl -n "$ARGOCD_NS" get secret "$REPO_SECRET" >/dev/null 2>&1; then
  kubectl -n "$ARGOCD_NS" create secret generic "$REPO_SECRET" \
    --from-literal=type=oci --from-literal=url="$BUNDLE_URL" \
    --from-literal=username=AWS --from-literal=password= \
    --dry-run=client -o yaml \
    | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
    | kubectl apply -f - >/dev/null
else
  kubectl -n "$ARGOCD_NS" patch secret "$REPO_SECRET" --type merge \
    -p "{\"stringData\":{\"type\":\"oci\",\"url\":\"$BUNDLE_URL\",\"username\":\"AWS\"}}" >/dev/null
fi

kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    resourceNames: ["$REPO_SECRET"]
    verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: argocd-ecr-token
subjects:
  - kind: ServiceAccount
    name: argocd-ecr-token
    namespace: $ARGOCD_NS
---
# ECR tokens last 12 hours; refreshed every 6. The aws-cli container mints the
# token (Pod Identity, read-only on $ECR_DEPLOY_REPOSITORY) and writes a patch;
# the curl container applies it with the service account's narrow RBAC.
apiVersion: batch/v1
kind: CronJob
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
spec:
  schedule: "17 */6 * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 2
  jobTemplate:
    spec:
      backoffLimit: 2
      activeDeadlineSeconds: 300
      template:
        spec:
          serviceAccountName: argocd-ecr-token
          restartPolicy: Never
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            runAsGroup: 1000
            seccompProfile:
              type: RuntimeDefault
          initContainers:
            - name: mint
              image: $AWS_CLI_IMAGE
              command: ["/bin/bash", "-ec"]
              args:
                - |
                  token="\$(aws ecr get-login-password --region $AWS_REGION)"
                  printf '{"stringData":{"password":"%s"}}' "\$token" > /work/patch.json
              env:
                - name: HOME
                  value: /tmp
              volumeMounts:
                - { name: work, mountPath: /work }
                - { name: tmp, mountPath: /tmp }
              resources:
                requests: { cpu: 20m, memory: 64Mi }
                limits: { memory: 256Mi }
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: { drop: ["ALL"] }
          containers:
            - name: store
              image: $CURL_IMAGE
              command: ["/bin/sh", "-ec"]
              args:
                - |
                  sa=/var/run/secrets/kubernetes.io/serviceaccount
                  curl --fail --silent --show-error --cacert "\$sa/ca.crt" \\
                    -H "Authorization: Bearer \$(cat "\$sa/token")" \\
                    -H "Content-Type: application/merge-patch+json" \\
                    -X PATCH --data @/work/patch.json \\
                    "https://kubernetes.default.svc/api/v1/namespaces/$ARGOCD_NS/secrets/$REPO_SECRET" >/dev/null
                  echo "ECR token for Argo CD refreshed."
              volumeMounts:
                - { name: work, mountPath: /work, readOnly: true }
              resources:
                requests: { cpu: 10m, memory: 16Mi }
                limits: { memory: 64Mi }
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: { drop: ["ALL"] }
          volumes:
            - { name: work, emptyDir: { medium: Memory } }
            - { name: tmp, emptyDir: {} }
EOF

# Fill the token now rather than waiting for the schedule.
job="argocd-ecr-token-$(date +%s)"
kubectl -n "$ARGOCD_NS" create job "$job" --from=cronjob/argocd-ecr-token >/dev/null
if ! kubectl -n "$ARGOCD_NS" wait --for=condition=complete "job/$job" --timeout=180s >/dev/null; then
  echo "::error::Could not mint the ECR token for Argo CD (job $job)."
  kubectl -n "$ARGOCD_NS" logs "job/$job" --all-containers --tail=30 || true
  echo "::error::Check the Pod Identity association argocd/argocd-ecr-token (role axoview-${ENV_NAME}-argocd-ecr in modules/environment/gitops.tf)."
  exit 1
fi
kubectl -n "$ARGOCD_NS" delete job "$job" --wait=false >/dev/null
echo "Argo CD can pull $BUNDLE_URL (token refreshed every 6 hours)."

# --- 4. Image Updater (dev only) ----------------------------------------------
if [ "$ENV_NAME" = dev ]; then
  # Registry entry and ECR login script: the CLI in the Image Updater image gets
  # credentials from Pod Identity; ECR tokens last 12h, refreshed every 10h.
  cat > "$tmp/image-updater-ecr.yaml" <<EOF
config:
  registries:
    - name: ECR
      api_url: https://$REGISTRY
      prefix: $REGISTRY
      ping: yes
      insecure: no
      credentials: ext:/scripts/ecr-login.sh
      credsexpire: 10h
authScripts:
  scripts:
    ecr-login.sh: |
      #!/bin/sh
      aws ecr get-authorization-token --region $AWS_REGION --output text \\
        --query 'authorizationData[0].authorizationToken' | base64 -d
      echo
EOF
  helm_ensure argocd-image-updater argocd-image-updater "$IMAGE_UPDATER_CHART_VERSION" \
    "$ROOT/deploy/k8s/argocd/image-updater-values.yaml" "$tmp/image-updater-ecr.yaml"

  kubectl apply -f - <<EOF
apiVersion: argocd-image-updater.argoproj.io/v1alpha1
kind: ImageUpdater
metadata:
  name: axoview
  namespace: $ARGOCD_NS
spec:
  # Pins go on the Application itself (spec.source.kustomize.images), not Git:
  # no Git credentials needed. After a rebuild the Application starts without
  # them and Image Updater re-pins the newest release on its next pass.
  writeBackConfig:
    method: argocd
  applicationRefs:
    - namePattern: axoview
      commonUpdateSettings:
        # Newest release image of either release branch. Tags are immutable in
        # ECR, and master-<sha> images reach dev first, which is what lets the
        # Promote dev to prod workflow copy a release dev has already run.
        updateStrategy: newest-build
        allowTags: "regexp:^(dev|master)-[0-9a-f]{40}$"
        forceUpdate: true
      images:
        - alias: api
          imageName: $REGISTRY/$ECR_REPOSITORY
          manifestTargets:
            kustomize:
              name: axoview-api
        - alias: frontend
          imageName: $REGISTRY/$ECR_FRONTEND_REPOSITORY
          manifestTargets:
            kustomize:
              name: axoview-frontend
EOF
  echo "Image Updater sets new $REGISTRY release images on the dev Application."
fi

# --- 5. Remove the retired in-cluster Grafana/Loki stack -----------------------
# CloudWatch is the current observability destination. Delete the old Argo CD
# Applications first, then remove Helm releases and their now-unused namespace.
for app in axoview-observability axoview-loki axoview-alloy; do
  kubectl -n "$ARGOCD_NS" delete application "$app" --ignore-not-found=true --wait=true
done
for release in axoview-observability axoview-loki axoview-alloy; do
  if helm list -n monitoring -q 2>/dev/null | grep -Fxq "$release"; then
    helm uninstall "$release" -n monitoring --wait
  fi
done
kubectl delete namespace monitoring --ignore-not-found=true --wait=true

# --- 6. Application -----------------------------------------------------------
if [ "$ENV_NAME" = prod ] && ! "$ROOT/.github/scripts/check-k8s-manifests.sh" --require-master "$ROOT/deploy/k8s/$OVERLAY" >/dev/null 2>&1; then
  echo "::notice::deploy/k8s/$OVERLAY is not pinned to a master release yet; the prod Application is created by the first Apply after a Promote dev to prod PR is merged."
  exit 0
fi

# Never put spec.source.kustomize in this manifest: in dev, Image Updater owns
# it, and kubectl apply leaves fields it did not set alone. (The dev seed below
# sets it once, with create/patch, which apply does not track.)
SYNC_STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
APP_EXISTED=false
kubectl -n "$ARGOCD_NS" get application axoview >/dev/null 2>&1 && APP_EXISTED=true
cat > "$tmp/application.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: axoview
  namespace: $ARGOCD_NS
  # Deliberately no resources-finalizer: deleting this Application (or the
  # whole cluster during destroy) never waits on the Argo CD controller.
spec:
  project: default
  source:
    repoURL: $BUNDLE_URL
    targetRevision: $ENV_NAME
    path: $OVERLAY
  destination:
    server: https://kubernetes.default.svc
    namespace: $APP_NS
  # The HPA owns the replica count; without this, self-heal would keep
  # resetting it to the 2 in the manifests.
  ignoreDifferences:
    - group: apps
      kind: Deployment
      name: axoview-api
      jsonPointers:
        - /spec/replicas
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - RespectIgnoreDifferences=true
    retry:
      limit: 3
      backoff:
        duration: 10s
        factor: 2
        maxDuration: 2m
EOF

# Dev's base manifests carry placeholder images (axoview-api, axoview-frontend)
# until Image Updater pins a release on the Application. A new Application
# would sync those first, and that sync can only fail (ImagePullBackOff, no
# smoke test, no frontend): start it on the newest release in ECR instead.
# Image Updater takes over from there.
newest_release_tag() {   # newest_release_tag <repository>: newest dev-/master-<sha> by push time
  { aws ecr describe-images --region "$AWS_REGION" --repository-name "$1" \
      --filter tagStatus=TAGGED --output json 2>/dev/null || echo '{}'; } \
    | jq -r '[.imageDetails[]? | select(.imageTags != null)
              | {at: .imagePushedAt, tag: (.imageTags[] | select(test("^(dev|master)-[0-9a-f]{40}$")))}]
             | sort_by(.at) | last | .tag // empty'
}
SEED_IMAGES='[]'
if [ "$ENV_NAME" = dev ]; then
  PINNED="$(kubectl -n "$ARGOCD_NS" get application axoview -o json 2>/dev/null | jq '.spec.source.kustomize.images // [] | length' || echo 0)"
  if [ "${PINNED:-0}" -eq 0 ]; then
    API_TAG="$(newest_release_tag "$ECR_REPOSITORY")"
    FRONTEND_TAG="$API_TAG"
    if [ -n "$API_TAG" ] && ! aws ecr describe-images --region "$AWS_REGION" --repository-name "$ECR_FRONTEND_REPOSITORY" \
        --image-ids imageTag="$API_TAG" >/dev/null 2>&1; then
      FRONTEND_TAG="$(newest_release_tag "$ECR_FRONTEND_REPOSITORY")"
    fi
    if [ -n "$API_TAG" ] && [ -n "$FRONTEND_TAG" ]; then
      SEED_IMAGES="$(jq -cn --arg api "axoview-api=$REGISTRY/$ECR_REPOSITORY:$API_TAG" \
        --arg fe "axoview-frontend=$REGISTRY/$ECR_FRONTEND_REPOSITORY:$FRONTEND_TAG" '[$api, $fe]')"
      echo "Dev starts on the newest release in ECR: api $API_TAG, frontend $FRONTEND_TAG (Image Updater keeps it current)."
    else
      echo "::warning title=No release image::ECR has no dev-<sha> or master-<sha> image in $ECR_REPOSITORY / $ECR_FRONTEND_REPOSITORY yet. Run Push images to ECR in the Axoview repository; until then the dev Application cannot deploy."
    fi
  fi
fi

if [ "$APP_EXISTED" = false ] && [ "$SEED_IMAGES" != '[]' ]; then
  # create (not apply) keeps the seed out of last-applied, so later applies
  # never remove Image Updater's pins.
  kubectl create -f "$tmp/application.yaml" --dry-run=client -o json \
    | jq --argjson images "$SEED_IMAGES" '.spec.source.kustomize.images = $images' \
    | kubectl create -f - >/dev/null
else
  kubectl apply -f "$tmp/application.yaml" >/dev/null
  if [ "$SEED_IMAGES" != '[]' ]; then
    kubectl -n "$ARGOCD_NS" patch application axoview --type merge \
      -p "$(jq -cn --argjson images "$SEED_IMAGES" '{spec: {source: {kustomize: {images: $images}}}}')" >/dev/null
  fi
fi

# New SSM values (e.g. a rebuilt Cognito pool) only reach running pods on restart.
if [ "$RUNTIME_CHANGED" = true ] && kubectl -n "$APP_NS" get deployment axoview-api >/dev/null 2>&1; then
  kubectl -n "$APP_NS" rollout restart deployment/axoview-api
fi
kubectl -n "$ARGOCD_NS" annotate application axoview argocd.argoproj.io/refresh=normal --overwrite >/dev/null
echo "Argo CD Application axoview follows $BUNDLE_URL:$ENV_NAME ($OVERLAY)."

# --- 7. Wait for Argo CD and say what it deployed ------------------------------
# Until now this job ended once the Application existed, so a failed sync only
# showed up as an old site. Wait for the sync to settle, print what runs, and
# fail with the reason when it does not deploy. A sync that failed before this
# run and is not being retried is started again once.
ARGO_SYNC_FAILED=false
ARGO_WAIT_SECONDS="${ARGO_WAIT_SECONDS:-900}"

argo_summary() {   # argo_summary <application json>
  jq -r '"sync=\(.status.sync.status // "-") health=\(.status.health.status // "-") operation=\(.status.operationState.phase // "none")"
         + " images=\([.status.summary.images[]? | split("/") | last] | join(",") | if . == "" then "-" else . end)"' <<<"$1"
}

note_if_any() {   # note_if_any <title>: annotate stdin, unless it is empty
  local text
  text="$(cat)"
  [ -n "$text" ] && annotate "$1" <<<"$text"
  return 0
}

argo_sync_diagnostics() {   # argo_sync_diagnostics <application json>; never fails
  local app="$1" failed_jobs job
  { jq -r '.status.operationState.message // empty' <<<"$app" || true; } | note_if_any "Argo CD operation message"
  { jq -r '.status.operationState.syncResult.resources[]?
          | select((.status // "") != "Synced" or (.hookPhase // "") == "Failed" or (.hookPhase // "") == "Error")
          | "\(.kind)/\(.name) \(.hookType // "") \(.hookPhase // .status // "") \(.message // "")"' <<<"$app" || true; } \
    | note_if_any "Resources and hooks that did not sync"
  { jq -r '.status.resources[]? | select(.health and .health.status != "Healthy")
          | "\(.kind)/\(.name) \(.health.status) \(.health.message // "")"' <<<"$app" || true; } \
    | note_if_any "Unhealthy resources"
  { kubectl -n "$APP_NS" get pods -l app=axoview-api -o json 2>/dev/null \
      | jq -r '.items[] | "\(.metadata.name) \(.status.phase) " + ([.status.containerStatuses[]? | "\(.name): \(.state.waiting.reason // .state.terminated.reason // "running") \(.state.waiting.message // "" | .[0:160]) image=\(.image | split("/") | last)"] | join("; "))' \
      || true; } | note_if_any "API pods"
  failed_jobs="$({ kubectl -n "$APP_NS" get jobs -o json 2>/dev/null \
    | jq -r '.items[] | select([.status.conditions[]? | select(.type == "Failed" and .status == "True")] | length > 0) | .metadata.name' \
    || true; })"
  for job in $failed_jobs; do
    { kubectl -n "$APP_NS" logs "job/$job" --all-containers --tail=25 2>&1 || true; } | note_if_any "Failed job $job (last log lines)"
  done
  { kubectl -n "$APP_NS" get events --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -10 || true; } \
    | note_if_any "Warning events in $APP_NS"
  if [ "$ENV_NAME" = dev ]; then
    { kubectl -n "$ARGOCD_NS" logs -l app.kubernetes.io/name=argocd-image-updater --tail=300 2>&1 \
        | grep -iE 'level=(error|warn)' | tail -8 | cut -c1-400 || true; } | note_if_any "Image Updater errors"
  fi
  return 0
}

RESYNC_REQUESTED=false
DEGRADED_CHECKS=0
APP_JSON='{}'
deadline=$(( $(date +%s) + ARGO_WAIT_SECONDS ))
outcome=timeout
while [ "$(date +%s)" -lt "$deadline" ]; do
  APP_JSON="$(kubectl -n "$ARGOCD_NS" get application axoview -o json 2>/dev/null || echo '{}')"
  PHASE="$(jq -r '.status.operationState.phase // "none"' <<<"$APP_JSON")"
  FINISHED="$(jq -r '.status.operationState.finishedAt // ""' <<<"$APP_JSON")"
  SYNC="$(jq -r '.status.sync.status // "Unknown"' <<<"$APP_JSON")"
  HEALTH="$(jq -r '.status.health.status // "Unknown"' <<<"$APP_JSON")"
  PINS="$(jq '.spec.source.kustomize.images // [] | length' <<<"$APP_JSON")"
  # Argo CD removes the refresh annotation once it has compared the new
  # bundle; before that, Synced/Healthy may still describe the old release.
  if [ "$(jq -r '.metadata.annotations["argocd.argoproj.io/refresh"] // empty' <<<"$APP_JSON")" != "" ]; then
    sleep 5; continue
  fi
  if [ "$ENV_NAME" = dev ] && [ "$PINS" -eq 0 ]; then
    sleep 10; continue   # no release image set yet: nothing deployable
  fi
  case "$PHASE" in
    Running|Terminating) sleep 10; continue ;;
    Failed|Error)
      if [ -n "$FINISHED" ] && [[ "$FINISHED" > "$SYNC_STARTED" || "$FINISHED" == "$SYNC_STARTED" ]]; then
        outcome=failed; break
      fi
      if [ "$SYNC" = OutOfSync ] && [ "$RESYNC_REQUESTED" = false ]; then
        echo "The last sync ($FINISHED) failed and Argo CD is not retrying it: starting a new sync."
        kubectl -n "$ARGOCD_NS" patch application axoview --type merge \
          -p '{"operation":{"initiatedBy":{"username":"argocd-bootstrap"},"sync":{"syncStrategy":{"hook":{}}}}}' >/dev/null
        RESYNC_REQUESTED=true
      fi
      sleep 10; continue ;;
  esac
  if [ "$SYNC" = Synced ] && [ "$HEALTH" = Healthy ]; then
    outcome=deployed; break
  fi
  # Synced but Degraded with nothing running for 3 minutes: it will not heal.
  if [ "$SYNC" = Synced ] && [ "$HEALTH" = Degraded ]; then
    DEGRADED_CHECKS=$((DEGRADED_CHECKS + 1))
    [ "$DEGRADED_CHECKS" -ge 18 ] && { outcome=failed; break; }
  else
    DEGRADED_CHECKS=0
  fi
  sleep 10
done

# Report the state that decided the outcome; on a timeout, the latest one.
[ "$outcome" = timeout ] && APP_JSON="$(kubectl -n "$ARGOCD_NS" get application axoview -o json 2>/dev/null || echo '{}')"
SUMMARY="$(argo_summary "$APP_JSON")"
case "$outcome" in
  deployed)
    echo "::notice title=Argo CD $ENV_NAME::Deployed: $SUMMARY" ;;
  failed)
    echo "::error title=Argo CD $ENV_NAME::The sync failed: $SUMMARY. The warnings below say which resource or hook failed and why."
    argo_sync_diagnostics "$APP_JSON"
    ARGO_SYNC_FAILED=true ;;
  timeout)
    if [ "$ENV_NAME" = dev ] && [ "$(jq '.spec.source.kustomize.images // [] | length' <<<"$APP_JSON")" -eq 0 ]; then
      echo "::error title=Argo CD $ENV_NAME::No release image is set on the dev Application after $((ARGO_WAIT_SECONDS / 60)) minutes (Image Updater has not pinned one): $SUMMARY."
    else
      echo "::error title=Argo CD $ENV_NAME::Not deployed after $((ARGO_WAIT_SECONDS / 60)) minutes: $SUMMARY."
    fi
    argo_sync_diagnostics "$APP_JSON"
    ARGO_SYNC_FAILED=true ;;
esac

[ "$ALB_ROLLOUT_FAILED" = false ] && [ "$CANARY_FAILED" = false ] && [ "$ARGO_SYNC_FAILED" = false ] || exit 1
