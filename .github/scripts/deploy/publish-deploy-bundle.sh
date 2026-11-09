#!/usr/bin/env bash
# Publish what an environment's Argo CD deploys: deploy/k8s/base plus
# deploy/k8s/overlays/<env>, as one OCI artifact in the axoview-deploy ECR
# repository.
#
#   publish-deploy-bundle.sh <dev|prod>
#
# Tags: <env> (moves; Argo CD follows it like a branch) and <env>-<git sha>
# (kept, a record of every publish). Argo CD's Application points at
#   oci://<registry>/<repo>  targetRevision <env>  path overlays/<env>
#
# Prod publishes only a pinned overlay (both images master-<sha> from one
# commit, written by the Promote dev to prod PR); until the first promotion
# there is nothing to publish. Dev's images are set on the Application by Argo
# CD Image Updater, so its overlay may stay unpinned.
#
# Needs AWS credentials that may push to the repository (the Terraform role),
# AWS_REGION, and GITHUB_SHA. Installs ORAS (pinned, checksum-verified) if missing.
set -euo pipefail

ENV_NAME="${1:?usage: publish-deploy-bundle.sh <dev|prod>}"
case "$ENV_NAME" in dev|prod) ;; *) echo "::error::Unknown environment '$ENV_NAME'."; exit 1 ;; esac
: "${AWS_REGION:?AWS_REGION is not set}"
SHA="${GITHUB_SHA:?GITHUB_SHA is not set}"
ORAS_VERSION="1.3.4"
ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
OVERLAY="$ROOT/deploy/k8s/overlays/$ENV_NAME/kustomization.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

if [ "$ENV_NAME" = prod ]; then
  # Same rule as check-k8s-manifests.sh --require-master, read from the overlay
  # itself so this needs no kubectl on the runner.
  if ! python3 - "$OVERLAY" <<'PY'
import re, sys, yaml
images = {i.get("name"): i for i in (yaml.safe_load(open(sys.argv[1])).get("images") or [])}
tags = [(images.get(n) or {}).get("newTag", "") for n in ("axoview-api", "axoview-frontend")]
ok = all(re.fullmatch(r"master-[0-9a-f]{40}", t) for t in tags) and len(set(tags)) == 1
sys.exit(0 if ok else 1)
PY
  then
    echo "::notice::deploy/k8s/overlays/prod is not pinned to a master release yet; no prod bundle to publish (Promote dev to prod pins it)."
    exit 0
  fi
fi

repo="${ECR_DEPLOY_REPOSITORY:-$(aws ssm get-parameter --name /axoview/bootstrap/ecr_deploy_repository \
  --query Parameter.Value --output text)}"
account="$(aws sts get-caller-identity --query Account --output text)"
registry="$account.dkr.ecr.$AWS_REGION.amazonaws.com"

# ORAS, pinned and checksum-verified, kept between runs. An apply used to
# download it from GitHub Releases every time, so a 504 from there failed the
# apply after Terraform had already succeeded and skipped the Argo CD sync.
# Now the verified binary is kept in the runner's tool cache (with its digest,
# re-checked on every use), and a download retries.
oras_ok() { command -v oras >/dev/null && oras version 2>/dev/null | grep -q "Version: *$ORAS_VERSION"; }
if ! oras_ok; then
  cache="${ORAS_CACHE_DIR:-${RUNNER_TOOL_CACHE:-$HOME/.cache}/oras/$ORAS_VERSION}"
  if [ -x "$cache/oras" ] && [ -f "$cache/oras.sha256" ] \
    && (cd "$cache" && sha256sum -c --quiet oras.sha256 >/dev/null 2>&1); then
    PATH="$cache:$PATH"
  fi
fi
if ! oras_ok; then
  case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "::error::Unsupported CPU $(uname -m)."; exit 1 ;; esac
  base="${ORAS_DOWNLOAD_BASE:-https://github.com/oras-project/oras/releases/download}/v$ORAS_VERSION"
  file="oras_${ORAS_VERSION}_linux_${arch}.tar.gz"
  fetch() {
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 --connect-timeout 20 --max-time 300 "$1" -o "$2"
  }
  fetch "$base/$file" "$tmp/$file"
  fetch "$base/oras_${ORAS_VERSION}_checksums.txt" "$tmp/checksums.txt"
  (cd "$tmp" && grep " $file\$" checksums.txt | sha256sum -c --quiet -)
  mkdir -p "$tmp/bin" && tar -xzf "$tmp/$file" -C "$tmp/bin" oras
  PATH="$tmp/bin:$PATH"
  # Keep it for the next run. Best effort: a cache that cannot be written only
  # means another download next time. Written under a temporary name and moved,
  # so a concurrent run never sees half a binary.
  if mkdir -p "$cache" 2>/dev/null && cp "$tmp/bin/oras" "$cache/.oras.$$" 2>/dev/null; then
    (cd "$cache" && mv -f ".oras.$$" oras && sha256sum oras > ".oras.sha256.$$" && mv -f ".oras.sha256.$$" oras.sha256) \
      || echo "::warning::Could not keep ORAS in $cache; the next run downloads it again."
  fi
fi

# The bundle: base/ and overlays/<env>/ with their relative paths intact.
mkdir -p "$tmp/bundle/overlays"
cp -R "$ROOT/deploy/k8s/base" "$tmp/bundle/base"
cp -R "$ROOT/deploy/k8s/overlays/$ENV_NAME" "$tmp/bundle/overlays/$ENV_NAME"
tar -czf "$tmp/bundle.tar.gz" -C "$tmp/bundle" .

# BUNDLE_OCI_LAYOUT=<dir> (tests): write to a local OCI layout instead of ECR.
target="$registry/$repo:$ENV_NAME,$ENV_NAME-$SHA"; layout=()
if [ -n "${BUNDLE_OCI_LAYOUT:-}" ]; then
  target="$BUNDLE_OCI_LAYOUT:$ENV_NAME,$ENV_NAME-$SHA"; layout=(--oci-layout)
else
  aws ecr get-login-password | oras login --username AWS --password-stdin "$registry" >/dev/null
fi
(cd "$tmp" && oras push "${layout[@]}" "$target" \
  --annotation "org.opencontainers.image.revision=$SHA" \
  --annotation "org.opencontainers.image.source=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}" \
  --annotation "org.opencontainers.image.title=axoview-$ENV_NAME" \
  "bundle.tar.gz:application/vnd.oci.image.layer.v1.tar+gzip")
[ -n "${BUNDLE_OCI_LAYOUT:-}" ] || oras logout "$registry" >/dev/null 2>&1 || true

echo "Published $registry/$repo:$ENV_NAME ($ENV_NAME-$SHA)."
{
  echo "### Deploy bundle ($ENV_NAME)"
  echo
  # shellcheck disable=SC2016  # backticks are Markdown
  printf -- '- `%s:%s` (also `%s-%s`)\n' "$registry/$repo" "$ENV_NAME" "$ENV_NAME" "$SHA"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
