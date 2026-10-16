#!/usr/bin/env bash
# Pin an environment's Kubernetes overlay to one immutable Axoview release.
#
#   set-k8s-release.sh <dev|prod> <image-repository> <sha256:digest> <release-sha>
#
# Rewrites deploy/k8s/overlays/<env>/kustomization.yaml. The deploy workflow
# commits the result; Argo CD in that environment's cluster syncs it. The image
# is pinned by digest, so the commit fully identifies what runs.
set -euo pipefail

ENV_NAME="${1:?usage: set-k8s-release.sh <dev|prod> <image-repository> <digest> <release-sha>}"
IMAGE_REPOSITORY="${2:?image repository required}"
DIGEST="${3:?digest required}"
RELEASE_SHA="${4:?release sha required}"

case "$ENV_NAME" in dev|prod) ;; *) echo "::error::Unknown environment '$ENV_NAME'." >&2; exit 1 ;; esac
[[ "$IMAGE_REPOSITORY" =~ ^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/[a-z0-9._/-]+$ ]] || {
  echo "::error::Image repository '$IMAGE_REPOSITORY' is not an ECR repository URI (no tag or digest)." >&2; exit 1; }
[[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::Digest '$DIGEST' is malformed." >&2; exit 1; }
[[ "$RELEASE_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::Release SHA '$RELEASE_SHA' is malformed." >&2; exit 1; }

ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
OUT="$ROOT/deploy/k8s/overlays/$ENV_NAME/kustomization.yaml"

cat > "$OUT" <<EOF
# Written by .github/scripts/set-k8s-release.sh from the Deploy Axoview release
# workflow; Argo CD in the $ENV_NAME cluster syncs it. Deploy a release with that
# workflow rather than editing this file. Rolling back = deploying an older SHA
# (or reverting the commit that changed this file).
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

resources:
  - ../../base

images:
  - name: axoview-api
    newName: $IMAGE_REPOSITORY
    digest: $DIGEST

patches:
  - target:
      kind: Deployment
      name: axoview-api
    patch: |-
      - op: add
        path: /metadata/annotations
        value:
          axoview/release-sha: "$RELEASE_SHA"
EOF

echo "Pinned $ENV_NAME to $IMAGE_REPOSITORY@$DIGEST (release $RELEASE_SHA)."
