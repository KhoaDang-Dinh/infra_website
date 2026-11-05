# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

# --- 6. Application -----------------------------------------------------------
if [ "$ENV_NAME" = prod ] && ! "$ROOT/.github/scripts/deploy/check-k8s-manifests.sh" --require-master "$ROOT/deploy/k8s/$OVERLAY" >/dev/null 2>&1; then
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
