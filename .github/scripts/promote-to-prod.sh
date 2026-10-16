#!/usr/bin/env bash
# Copy the release dev is running into the prod overlay.
#
#   promote-to-prod.sh [dev-ref]      (default origin/dev)
#
# Reads the images Argo CD Image Updater pinned in deploy/k8s/overlays/dev on
# the dev branch and writes the same pins to deploy/k8s/overlays/prod in the
# current checkout (main). Refuses anything but one master-<sha> release (both
# images from the same Axoview master commit): prod only runs code that went
# through master and has already been deployed to dev.
#
# Prints the release SHA on stdout; GITHUB_OUTPUT gets sha=<sha> and
# changed=true|false.
set -euo pipefail

DEV_REF="${1:-origin/dev}"
ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

dev_overlay="$(git -C "$ROOT" show "$DEV_REF:deploy/k8s/overlays/dev/kustomization.yaml")"
read -r api_repo api_tag frontend_repo frontend_tag < <(python3 -c '
import sys, yaml
images = {i["name"]: i for i in (yaml.safe_load(sys.stdin).get("images") or [])}
def ref(name):
    i = images.get(name) or {}
    return i.get("newName", "-"), i.get("newTag", "-")
print(*ref("axoview-api"), *ref("axoview-frontend"))
' <<<"$dev_overlay")

if [ "$api_tag" = "-" ] || [ "$frontend_tag" = "-" ]; then
  echo "::error::dev is not pinned to a release yet (no images in $DEV_REF:deploy/k8s/overlays/dev). Push images from Axoview and let Image Updater deploy them to dev first."
  exit 1
fi
if [[ ! "$api_tag" =~ ^master-[0-9a-f]{40}$ ]] || [ "$api_tag" != "$frontend_tag" ]; then
  echo "::error::dev runs api $api_tag and frontend $frontend_tag. Prod takes only a master release with both images from one commit: run Push images to ECR on Axoview master, wait for dev to pick it up, then promote."
  exit 1
fi
sha="${api_tag#master-}"

"$ROOT/.github/scripts/write-overlay.sh" prod "$api_repo" "$api_tag" "$frontend_repo" "$frontend_tag" >&2
"$ROOT/.github/scripts/check-k8s-manifests.sh" --require-master "$ROOT/deploy/k8s/overlays/prod" >&2

changed=true
git -C "$ROOT" diff --quiet -- deploy/k8s/overlays/prod && changed=false
{ echo "sha=$sha"; echo "changed=$changed"; } >> "${GITHUB_OUTPUT:-/dev/null}"
[ "$changed" = true ] || echo "Prod already runs master-$sha." >&2
echo "$sha"
