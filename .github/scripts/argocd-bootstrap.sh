#!/usr/bin/env bash
# Make an environment's cluster ready for Argo CD to deploy Axoview. Runs in
# Deploy Axoview release after the overlay commit, with the deployer role's
# cluster access, and is safe to repeat: each part changes only what differs.
#
#   1. axoview namespace and the axoview-runtime-config ConfigMap, built from
#      the Terraform SSM outputs the workflow loaded. Not stored in Git: Cognito
#      IDs and bucket names change whenever the environment is rebuilt. When the
#      values change, the API pods are restarted to pick them up.
#   2. Argo CD itself (Helm chart pinned below, values in deploy/k8s/argocd).
#   3. Read-only access to this repository (deploy key from a GitHub secret).
#   4. The axoview Application: <branch>:deploy/k8s/overlays/<env>.
#
# Destroy safety: Argo CD and the Application live only inside the cluster and
# are not in Terraform state. The Application has no resources-finalizer, so
# nothing waits on the Argo CD controller while the cluster is deleted, and
# check-k8s-manifests.sh keeps AWS-creating objects out of what it syncs.
#
# Needs kubectl (configured), helm, jq, python3 and these variables:
#   ENV_NAME, GIT_BRANCH, GITHUB_REPOSITORY, ARGOCD_REPO_SSH_KEY,
#   PUBLIC_BASE_URL, DATA_BUCKET, DYNAMODB_TABLE,
#   COGNITO_USER_POOL_ID, COGNITO_CLIENT_ID, COGNITO_ISSUER
set -euo pipefail

ARGOCD_CHART_VERSION="10.10.5"   # Argo CD v3.5.5
ARGOCD_NS=argocd
APP_NS=axoview
ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
VALUES="$ROOT/deploy/k8s/argocd/values.yaml"

for name in ENV_NAME GIT_BRANCH GITHUB_REPOSITORY ARGOCD_REPO_SSH_KEY PUBLIC_BASE_URL DATA_BUCKET \
            DYNAMODB_TABLE COGNITO_USER_POOL_ID COGNITO_CLIENT_ID COGNITO_ISSUER; do
  [ -n "${!name:-}" ] || { echo "::error::argocd-bootstrap.sh: $name is not set."; exit 1; }
done
case "$ENV_NAME" in dev|prod) ;; *) echo "::error::Unknown environment '$ENV_NAME'."; exit 1 ;; esac
REPO_URL="git@github.com:$GITHUB_REPOSITORY.git"

# --- 1. Namespace and runtime config -----------------------------------------
kubectl create namespace "$APP_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

desired_config="$(kubectl -n "$APP_NS" create configmap axoview-runtime-config \
  --from-literal=PUBLIC_BASE_URL="$PUBLIC_BASE_URL" \
  --from-literal=AXOVIEW_DATA_BUCKET="$DATA_BUCKET" \
  --from-literal=AXOVIEW_DYNAMODB_TABLE="$DYNAMODB_TABLE" \
  --from-literal=COGNITO_USER_POOL_ID="$COGNITO_USER_POOL_ID" \
  --from-literal=COGNITO_CLIENT_ID="$COGNITO_CLIENT_ID" \
  --from-literal=COGNITO_ISSUER="$COGNITO_ISSUER" \
  --dry-run=client -o json)"
live_data="$(kubectl -n "$APP_NS" get configmap axoview-runtime-config -o json 2>/dev/null | jq -S '.data' || echo null)"
CONFIG_CHANGED=false
if [ "$(jq -S '.data' <<<"$desired_config")" != "$live_data" ]; then
  kubectl apply -f - <<<"$desired_config" >/dev/null
  CONFIG_CHANGED=true
  echo "Runtime config updated from SSM."
else
  echo "Runtime config unchanged."
fi

# --- 2. Argo CD -----------------------------------------------------------------
python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml
want_values="$(python3 -c 'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1])) or {}))' "$VALUES" | jq -S .)"
release="$(helm list -n "$ARGOCD_NS" --filter '^argocd$' -o json 2>/dev/null | jq -c '.[0] // empty' || true)"
[ -n "$release" ] || release='{}'
live_chart="$(jq -r '.chart // empty' <<<"$release")"
live_status="$(jq -r '.status // empty' <<<"$release")"
live_values="$(helm get values argocd -n "$ARGOCD_NS" -o json 2>/dev/null | jq -S . || echo null)"

if [ "$live_chart" = "argo-cd-$ARGOCD_CHART_VERSION" ] && [ "$live_status" = "deployed" ] && [ "$live_values" = "$want_values" ]; then
  echo "Argo CD $ARGOCD_CHART_VERSION already installed with the current values."
else
  case "$live_status" in
    ""|deployed|failed) ;;
    *) echo "::error::Helm release argocd is '$live_status' (an earlier install was interrupted). Run 'helm rollback argocd -n $ARGOCD_NS' or uninstall it, then re-run."; exit 1 ;;
  esac
  echo "Installing Argo CD chart $ARGOCD_CHART_VERSION (was: ${live_chart:-not installed}, ${live_status:-n/a})."
  helm upgrade --install argocd argo-cd \
    --repo https://argoproj.github.io/argo-helm \
    --version "$ARGOCD_CHART_VERSION" \
    --namespace "$ARGOCD_NS" --create-namespace \
    --values "$VALUES" \
    --wait --timeout 10m
fi

# --- 3. Repository access ---------------------------------------------------------
key_file="$(mktemp)"
trap 'rm -f "$key_file"' EXIT
printf '%s\n' "$ARGOCD_REPO_SSH_KEY" > "$key_file"
kubectl -n "$ARGOCD_NS" create secret generic infra-website-repo \
  --from-literal=type=git \
  --from-literal=url="$REPO_URL" \
  --from-file=sshPrivateKey="$key_file" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
  | kubectl apply -f - >/dev/null
echo "Repository credential for $REPO_URL is in place."

# --- 4. Application -----------------------------------------------------------------
kubectl apply -f - <<EOF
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
    repoURL: $REPO_URL
    targetRevision: $GIT_BRANCH
    path: deploy/k8s/overlays/$ENV_NAME
  destination:
    server: https://kubernetes.default.svc
    namespace: $APP_NS
  # The HPA owns the replica count; without this, self-heal would keep
  # resetting it to the 2 in Git.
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

# Pick up new config now; an image change in the same deploy rolls the pods again
# anyway, so this only matters when config changed on its own.
if [ "$CONFIG_CHANGED" = "true" ] && kubectl -n "$APP_NS" get deployment axoview-api >/dev/null 2>&1; then
  kubectl -n "$APP_NS" rollout restart deployment/axoview-api
fi

# Ask Argo CD to look at Git now instead of on its next 2-3 minute poll.
kubectl -n "$ARGOCD_NS" annotate application axoview argocd.argoproj.io/refresh=normal --overwrite >/dev/null
echo "Argo CD Application axoview tracks $GIT_BRANCH:deploy/k8s/overlays/$ENV_NAME."
