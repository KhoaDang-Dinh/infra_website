#!/usr/bin/env bash
# Wait until Argo CD has rolled out an exact image.
#
#   argocd-wait.sh <expected-image> <overlay-commit> [timeout-seconds]
#
# Done when all of these hold at once:
#   - the revision Argo CD is synced to contains <overlay-commit> (the deploy's
#     own commit, or a later one on the branch),
#   - the axoview Application is Synced and Healthy,
#   - its last sync operation (which includes the PostSync smoke-test hook)
#     succeeded for the revision it is now synced to,
#   - the live Deployment's api container runs <expected-image>.
# Fails fast when that sync operation fails (e.g. the smoke test failed).
set -euo pipefail

EXPECTED_IMAGE="${1:?usage: argocd-wait.sh <expected-image> <overlay-commit> [timeout-seconds]}"
COMMIT="${2:?overlay commit required}"
TIMEOUT="${3:-900}"
deadline=$(( $(date +%s) + TIMEOUT ))

# Does Argo CD's revision include our commit? Fetches when the revision is newer
# than this checkout (someone pushed after the deploy committed).
includes_commit() {
  local rev="$1"
  [ "$rev" = "$COMMIT" ] && return 0
  [[ "$rev" =~ ^[0-9a-f]{40}$ ]] || return 1
  git cat-file -e "$rev^{commit}" 2>/dev/null || git fetch -q origin "$rev" 2>/dev/null || return 1
  git merge-base --is-ancestor "$COMMIT" "$rev"
}

last=""
while :; do
  app="$(kubectl -n argocd get application axoview -o json)"
  read -r sync health rev phase op_rev < <(jq -r '[
      .status.sync.status // "-",
      .status.health.status // "-",
      .status.sync.revision // "-",
      .status.operationState.phase // "-",
      .status.operationState.syncResult.revision // "-"
    ] | @tsv' <<<"$app")
  image="$(kubectl -n axoview get deployment axoview-api \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}' 2>/dev/null || true)"

  has_commit=no
  includes_commit "$rev" && has_commit=yes
  line="sync=$sync health=$health revision=${rev:0:12} has-commit=$has_commit operation=$phase image-matches=$([ "$image" = "$EXPECTED_IMAGE" ] && echo yes || echo no)"
  [ "$line" != "$last" ] && echo "$line"
  last="$line"

  if [ "$has_commit" = yes ] && [ "$op_rev" = "$rev" ] && { [ "$phase" = "Failed" ] || [ "$phase" = "Error" ]; }; then
    echo "::error::Argo CD sync of ${rev:0:12} failed: $(jq -r '.status.operationState.message // "no message"' <<<"$app")"
    jq -r '.status.operationState.syncResult.resources[]? | select(.status != "Synced" or (.hookPhase // "") == "Failed")
           | "  \(.kind)/\(.name): \(.hookPhase // .status) \(.message // "")"' <<<"$app"
    kubectl -n axoview logs job/axoview-api-smoke-test --tail=50 2>/dev/null || true
    exit 1
  fi

  if [ "$has_commit" = yes ] && [ "$sync" = "Synced" ] && [ "$health" = "Healthy" ] && [ "$phase" = "Succeeded" ] \
     && [ "$op_rev" = "$rev" ] && [ "$image" = "$EXPECTED_IMAGE" ]; then
    echo "Argo CD rolled out $EXPECTED_IMAGE at revision $rev; smoke test passed."
    echo "revision=$rev" >> "${GITHUB_OUTPUT:-/dev/null}"
    exit 0
  fi

  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "::error::Argo CD did not finish rolling out $EXPECTED_IMAGE within ${TIMEOUT}s ($line)."
    jq -r '.status.conditions[]? | "  \(.type): \(.message)"' <<<"$app"
    kubectl -n axoview get deployment,pods -o wide || true
    exit 1
  fi
  sleep 10
done
