# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

# --- 1. Namespace and config from SSM ---------------------------------------
kubectl create namespace "$APP_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# New API pods count as Ready only once the ALB sees them healthy (readiness
# gate injected by the AWS Load Balancer Controller), so a rolling update never
# removes old pods before the new ones take traffic.
kubectl label namespace "$APP_NS" elbv2.k8s.aws/pod-readiness-gate-inject=enabled --overwrite >/dev/null

RUNTIME_CHANGED=false
# Redis (collaboration cache and pub/sub): a Secret, never the ConfigMap.
# Compare only the secret's data; never print it.
if [ -n "${REDIS_URL:-}" ]; then
  REDIS_SECRET="$(kubectl -n "$APP_NS" create secret generic axoview-redis \
    --from-literal=REDIS_URL="$REDIS_URL" --dry-run=client -o json)"
  REDIS_LIVE="$(kubectl -n "$APP_NS" get secret axoview-redis -o json 2>/dev/null | jq -S '.data' || echo null)"
  if [ "$(jq -S '.data' <<<"$REDIS_SECRET")" != "$REDIS_LIVE" ]; then
    kubectl apply -f - <<<"$REDIS_SECRET" >/dev/null
    RUNTIME_CHANGED=true
  fi
  unset REDIS_SECRET REDIS_LIVE
fi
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
