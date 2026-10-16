#!/usr/bin/env bash
# Render Kustomize overlays and reject what would break the destroy workflows
# or an Argo CD sync.
#
#   check-k8s-manifests.sh [--require-pinned] <overlay-dir>...
#   check-k8s-manifests.sh --rendered <file> [--require-pinned]   (tests)
#
# Destroy runs `terraform destroy` on the VPC and cluster. Anything that makes
# an in-cluster controller create AWS resources (an Ingress or Gateway, a
# LoadBalancer Service, a PersistentVolumeClaim) is invisible to Terraform and
# leaves ENIs, security groups, load balancers or volumes behind; the VPC then
# cannot be deleted. The API is exposed through the Terraform-owned ALB on a
# NodePort instead, so none of these are needed.
#
# --require-pinned (used before a deploy commits): the API image must be an
# ECR image pinned by digest, never the base placeholder.
set -euo pipefail

REQUIRE_PINNED=false
RENDERED=""
DIRS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --require-pinned) REQUIRE_PINNED=true ;;
    --rendered) RENDERED="${2:?--rendered needs a file}"; shift ;;
    *) DIRS+=("$1") ;;
  esac
  shift
done

python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

check() {   # check <label> <rendered-yaml-file>
  REQUIRE_PINNED="$REQUIRE_PINNED" python3 - "$1" "$2" <<'PY'
import os, re, sys, yaml

label, path = sys.argv[1], sys.argv[2]
require_pinned = os.environ.get("REQUIRE_PINNED") == "true"
docs = [d for d in yaml.safe_load_all(open(path)) if d]
errors = []

def name(d):
    return f"{d.get('kind')}/{d.get('metadata', {}).get('name', '?')}"

for d in docs:
    kind = d.get("kind")
    spec = d.get("spec") or {}
    annotations = (d.get("metadata") or {}).get("annotations") or {}
    if kind in ("Ingress", "Gateway", "PersistentVolumeClaim"):
        errors.append(f"{name(d)}: a controller would create AWS resources outside Terraform (blocks destroy).")
    if kind == "Service":
        if spec.get("type") == "LoadBalancer":
            errors.append(f"{name(d)}: type LoadBalancer creates a load balancer outside Terraform (blocks destroy).")
        if any(k.startswith("service.beta.kubernetes.io/aws-load-balancer") for k in annotations):
            errors.append(f"{name(d)}: AWS load balancer annotations are not allowed.")
    if kind == "StatefulSet" and spec.get("volumeClaimTemplates"):
        errors.append(f"{name(d)}: volumeClaimTemplates create EBS volumes outside Terraform.")

deployments = [d for d in docs if d.get("kind") == "Deployment" and d["metadata"].get("name") == "axoview-api"]
if len(deployments) != 1:
    errors.append("expected exactly one Deployment/axoview-api.")
else:
    dep = deployments[0]
    selector = dep["spec"]["selector"].get("matchLabels")
    if selector != {"app": "axoview-api"}:
        errors.append(f"Deployment/axoview-api selector is {selector}; it must stay {{app: axoview-api}} (selectors are immutable).")
    containers = dep["spec"]["template"]["spec"]["containers"]
    api = [c for c in containers if c.get("name") == "api"]
    image = api[0]["image"] if api else ""
    pinned = re.fullmatch(r"[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/[a-z0-9._/-]+@sha256:[0-9a-f]{64}", image)
    if require_pinned and not pinned:
        errors.append(f"api container image '{image}' is not an ECR image pinned by digest.")
    print(f"{label}: {len(docs)} objects, api image {image}")

for e in errors:
    print(f"::error title=Kubernetes manifests ({label})::{e}")
sys.exit(1 if errors else 0)
PY
}

if [ -n "$RENDERED" ]; then
  check "$RENDERED" "$RENDERED"
  exit
fi

[ "${#DIRS[@]}" -gt 0 ] || { echo "usage: check-k8s-manifests.sh [--require-pinned] <overlay-dir>..." >&2; exit 2; }
status=0
for dir in "${DIRS[@]}"; do
  out="$(mktemp)"
  kubectl kustomize "$dir" > "$out"
  check "$dir" "$out" || status=1
  rm -f "$out"
done
exit "$status"
