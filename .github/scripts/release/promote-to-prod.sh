#!/usr/bin/env bash
# Copy the release dev is running into the prod overlay.
#
#   kubectl -n argocd get application axoview -o json > dev-app.json   (dev cluster)
#   promote-to-prod.sh dev-app.json
#
# Reads the images Argo CD Image Updater pinned on the dev Application
# (spec.source.kustomize.images) and writes the same pins to
# deploy/k8s/overlays/prod in the current checkout (main). Refuses unless
#   - dev's Application is Synced and Healthy and its last sync, which includes
#     the PostSync smoke test, succeeded, and
#   - both images are one master-<sha> release (same Axoview master commit):
#     prod only runs code that went through master and already works in dev.
#
# Prints the release SHA on stdout; GITHUB_OUTPUT gets sha=<sha> and
# changed=true|false.
set -euo pipefail

ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

# promote-to-prod.sh --release master-<sha>: pin exactly that release (used
# after a clean bake on the prod canary). Both images must exist in ECR;
# needs AWS_REGION, ECR_REPOSITORY and ECR_FRONTEND_REPOSITORY.
if [ "${1:-}" = --release ]; then
  release="${2:-}"
  if [[ ! "$release" =~ ^master-[0-9a-f]{40}$ ]]; then
    echo "::error::--release takes a master-<full commit sha> tag. Got: ${release:-nothing}"
    exit 1
  fi
  registry="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.$AWS_REGION.amazonaws.com"
  for repo in "$ECR_REPOSITORY" "$ECR_FRONTEND_REPOSITORY"; do
    if ! aws ecr describe-images --region "$AWS_REGION" --repository-name "$repo" --image-ids imageTag="$release" >/dev/null 2>&1; then
      echo "::error::$repo:$release is not in ECR; prod takes both images of one release."
      exit 1
    fi
  done
  sha="${release#master-}"
  "$ROOT/.github/scripts/deploy/write-overlay.sh" prod "$registry/$ECR_REPOSITORY" "$release" "$registry/$ECR_FRONTEND_REPOSITORY" "$release" >&2
  "$ROOT/.github/scripts/deploy/check-k8s-manifests.sh" --require-master "$ROOT/deploy/k8s/overlays/prod" >&2
  changed=true
  git -C "$ROOT" diff --quiet -- deploy/k8s/overlays/prod && changed=false
  { echo "sha=$sha"; echo "changed=$changed"; } >> "${GITHUB_OUTPUT:-/dev/null}"
  [ "$changed" = true ] || echo "Prod already runs $release." >&2
  {
    echo "## Production promotion candidate (explicit release)"
    echo
    echo "| Component | Image |"
    echo "|---|---|"
    echo "| API | $registry/$ECR_REPOSITORY:$release |"
    echo "| Frontend | $registry/$ECR_FRONTEND_REPOSITORY:$release |"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "$sha"
  exit 0
fi

APP_JSON="${1:?usage: promote-to-prod.sh <dev-application.json> | --release master-<sha>}"

read -r state api_repo api_tag frontend_repo frontend_tag sync_revision last_revision < <(python3 - "$APP_JSON" <<'PY'
import json, sys
app = json.load(open(sys.argv[1]))
st = app.get("status") or {}
sync, health = (st.get("sync") or {}), (st.get("health") or {})
op = st.get("operationState") or {}
ok = (sync.get("status") == "Synced" and health.get("status") == "Healthy"
      and op.get("phase") == "Succeeded")
state = "ok" if ok else f"sync={sync.get('status','-')}, health={health.get('status','-')}, last_sync={op.get('phase','-')}"
sync_revision = sync.get("revision") or "-"
last_revision = (op.get("syncResult") or {}).get("revision") or "-"

# Image Updater writes entries like "axoview-api=<registry>/<repo>:<tag>".
pins = {}
for entry in ((app.get("spec") or {}).get("source") or {}).get("kustomize", {}).get("images") or []:
    name, _, ref = entry.partition("=")
    if ref:
        pins[name] = ref
def split(ref):
    slash = ref.rfind("/")
    colon = ref.rfind(":")
    return (ref[:colon], ref[colon + 1:]) if colon > slash else (ref or "-", "-")
print(state, *split(pins.get("axoview-api", "")), *split(pins.get("axoview-frontend", "")), sync_revision, last_revision)
PY
)

if [ "$state" != ok ]; then
  echo "::error::dev is not settled ($state; current revision=$sync_revision; last successful sync revision=$last_revision). Promote only once dev is Synced, Healthy and its last sync, including the smoke test, succeeded."
  exit 1
fi
if [ "$api_tag" = "-" ] || [ "$frontend_tag" = "-" ]; then
  echo "::error::The dev Application has no image pins yet. Push images from Axoview and let Image Updater deploy them to dev first."
  exit 1
fi
if [[ ! "$api_tag" =~ ^master-[0-9a-f]{40}$ ]] || [ "$api_tag" != "$frontend_tag" ]; then
  echo "::error::dev runs api $api_tag and frontend $frontend_tag. Prod takes only a master release with both images from one commit: run Push images to ECR on Axoview master, wait for dev to pick it up, then promote."
  exit 1
fi
sha="${api_tag#master-}"

"$ROOT/.github/scripts/deploy/write-overlay.sh" prod "$api_repo" "$api_tag" "$frontend_repo" "$frontend_tag" >&2
"$ROOT/.github/scripts/deploy/check-k8s-manifests.sh" --require-master "$ROOT/deploy/k8s/overlays/prod" >&2

changed=true
git -C "$ROOT" diff --quiet -- deploy/k8s/overlays/prod && changed=false
{ echo "sha=$sha"; echo "changed=$changed"; } >> "${GITHUB_OUTPUT:-/dev/null}"
[ "$changed" = true ] || echo "Prod already runs master-$sha." >&2
{
  echo "## Production promotion candidate"
  echo
  echo "| Component | Image |"
  echo "|---|---|"
  echo "| API | $api_repo:$api_tag |"
  echo "| Frontend | $frontend_repo:$frontend_tag |"
  echo
  echo "- Dev Argo CD: Synced, Healthy; last sync succeeded."
  echo "- Current sync revision: $sync_revision"
  echo "- Last successful sync revision: $last_revision"
  echo "- Release: master-$sha"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
echo "$sha"
