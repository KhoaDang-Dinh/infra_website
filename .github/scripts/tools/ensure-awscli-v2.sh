#!/usr/bin/env bash
# Make sure `aws` on the self-hosted runner is the official AWS CLI v2 bundle.
#
# Distribution packages (dnf/apt "awscli") run on the system Python. On newer
# Python versions some commands, such as `aws s3api delete-objects`, abort
# while building their argument parser with "badly formed help string" and
# exit 255 before sending any request. The official bundle ships its own
# Python and is not affected.
set -euo pipefail

official() { aws --version 2>&1 | grep -qE '^aws-cli/2\.[0-9.]+ .*exe/'; }

# Later steps in this job look in /usr/local/bin first.
echo "/usr/local/bin" >> "${GITHUB_PATH:-/dev/null}"
export PATH="/usr/local/bin:$PATH"

if command -v aws >/dev/null 2>&1 && official; then
  echo "Official AWS CLI v2 present: $(aws --version 2>&1)"
  exit 0
fi

echo "Installing the official AWS CLI v2 (found: $(aws --version 2>&1 || echo none))."
case "$(uname -m)" in
  x86_64) ARCH=x86_64 ;;
  aarch64 | arm64) ARCH=aarch64 ;;
  *) echo "::error::Unsupported runner architecture $(uname -m) for the AWS CLI v2 installer."; exit 1 ;;
esac

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fsSL --retry 3 "https://awscli.amazonaws.com/awscli-exe-linux-$ARCH.zip" -o "$TMP/awscliv2.zip"
unzip -q "$TMP/awscliv2.zip" -d "$TMP"
sudo "$TMP/aws/install" --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli --update
hash -r

if ! official; then
  echo "::error::Installed AWS CLI v2, but 'aws' still resolves to $(command -v aws): $(aws --version 2>&1)"
  exit 1
fi
echo "Using $(command -v aws): $(aws --version 2>&1)"
