# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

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
