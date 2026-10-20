#!/usr/bin/env bash
# Render Kustomize overlays and reject what would break the destroy workflows
# or an Argo CD sync.
#
#   check-k8s-manifests.sh [--require-pinned] [--require-master] <overlay-dir>...
#   check-k8s-manifests.sh --rendered <file> [--require-pinned] [--require-master]   (tests)
#
# Destroy runs `terraform destroy` on the VPC and cluster. Anything that makes
# an in-cluster controller create AWS resources (an Ingress or Gateway, a
# LoadBalancer Service, a PersistentVolumeClaim) is invisible to Terraform and
# leaves ENIs, security groups, load balancers or volumes behind; the VPC then
# cannot be deleted. The API is exposed through the Terraform-owned ALB, whose
# target group the load balancer controller only fills with pod IPs
# (TargetGroupBinding), so none of these are needed.
#
# --require-pinned: the API image and the frontend image (the publish Job's
# init container) must be ECR release images (tag dev-<sha> / master-<sha>, or
# a digest), never the base placeholders.
# --require-master (prod): both must be master-<sha> builds of the same commit.
set -euo pipefail

REQUIRE_PINNED=false
REQUIRE_MASTER=false
RENDERED=""
DIRS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --require-pinned) REQUIRE_PINNED=true ;;
    --require-master) REQUIRE_PINNED=true; REQUIRE_MASTER=true ;;
    --rendered) RENDERED="${2:?--rendered needs a file}"; shift ;;
    *) DIRS+=("$1") ;;
  esac
  shift
done

python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

check() {   # check <label> <rendered-yaml-file>
  REQUIRE_PINNED="$REQUIRE_PINNED" REQUIRE_MASTER="$REQUIRE_MASTER" python3 - "$1" "$2" <<'PY'
import os, re, sys, yaml

label, path = sys.argv[1], sys.argv[2]
require_pinned = os.environ.get("REQUIRE_PINNED") == "true"
require_master = os.environ.get("REQUIRE_MASTER") == "true"
RELEASE = re.compile(r"[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/[a-z0-9._/-]+"
                     r"(?::(dev|master)-([0-9a-f]{40})|@sha256:[0-9a-f]{64})")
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
    images = {"api": api[0]["image"] if api else ""}

    jobs = [d for d in docs if d.get("kind") == "Job" and d["metadata"].get("name") == "axoview-frontend-publish"]
    if len(jobs) != 1:
        errors.append("expected exactly one Job/axoview-frontend-publish.")
    else:
        inits = jobs[0]["spec"]["template"]["spec"].get("initContainers") or []
        extract = [c for c in inits if c.get("name") == "extract"]
        images["frontend"] = extract[0]["image"] if extract else ""

    shas = set()
    for which, image in images.items():
        m = RELEASE.fullmatch(image)
        if require_pinned and not m:
            errors.append(f"{which} image '{image}' is not an ECR release image (tag dev-<sha>/master-<sha> or a digest).")
        if require_master and m and m.group(1) != "master":
            errors.append(f"{which} image '{image}' is not a master-<sha> build; prod only runs master releases.")
        if m and m.group(2):
            shas.add(m.group(2))
    if require_master and len(shas) > 1:
        errors.append(f"api and frontend images come from different commits ({', '.join(sorted(shas))}).")
    print(f"{label}: {len(docs)} objects, api {images.get('api')}, frontend {images.get('frontend', '-')}")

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
