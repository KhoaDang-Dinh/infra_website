#!/usr/bin/env bash
# Pin an environment's Kubernetes overlay to release images in ECR.
#
#   write-overlay.sh <dev|prod> <api-repository> <api-tag> <frontend-repository> <frontend-tag>
#
# Writes deploy/k8s/overlays/<env>/kustomization.yaml in the same shape Argo CD
# Image Updater writes for dev (images: newName + newTag). Tags are immutable
# in ECR, so a tag pins exactly one image. Used by the Promote dev to prod
# workflow and the manifests check.
set -euo pipefail

usage="usage: write-overlay.sh <dev|prod> <api-repository> <api-tag> <frontend-repository> <frontend-tag>"
ENV_NAME="${1:?$usage}"; API_REPO="${2:?$usage}"; API_TAG="${3:?$usage}"
FRONTEND_REPO="${4:?$usage}"; FRONTEND_TAG="${5:?$usage}"

case "$ENV_NAME" in dev|prod) ;; *) echo "::error::Unknown environment '$ENV_NAME'." >&2; exit 1 ;; esac
for repo in "$API_REPO" "$FRONTEND_REPO"; do
  [[ "$repo" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/[a-z0-9._/-]+$ ]] || {
    echo "::error::'$repo' is not an ECR repository URI (no tag or digest)." >&2; exit 1; }
done
for tag in "$API_TAG" "$FRONTEND_TAG"; do
  [[ "$tag" =~ ^(dev|master)-[0-9a-f]{40}$ ]] || {
    echo "::error::Tag '$tag' is not a release tag (dev-<sha> or master-<sha>)." >&2; exit 1; }
done

ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
cat > "$ROOT/deploy/k8s/overlays/$ENV_NAME/kustomization.yaml" <<YAML
# Release pin for $ENV_NAME, synced by Argo CD in the $ENV_NAME cluster.
# dev: written by Argo CD Image Updater when Axoview pushes new images to ECR.
# prod: written by the Promote dev to prod workflow (a pull request to main).
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

resources:
  - ../../base

images:
  - name: axoview-api
    newName: $API_REPO
    newTag: $API_TAG
  - name: axoview-frontend
    newName: $FRONTEND_REPO
    newTag: $FRONTEND_TAG
YAML
echo "Pinned $ENV_NAME to $API_REPO:$API_TAG and $FRONTEND_REPO:$FRONTEND_TAG."
