# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

# --- 2. Argo CD -----------------------------------------------------------------
helm_ensure argocd argo-cd "$ARGOCD_CHART_VERSION" "$ROOT/deploy/k8s/argocd/values.yaml"
