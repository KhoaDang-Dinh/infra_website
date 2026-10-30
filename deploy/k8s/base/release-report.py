"""Log what this Argo CD sync deployed, for the CloudWatch dashboard.

Runs as the axoview-release-report hooks (release-report.yaml): PostSync after
a successful sync, SyncFail after a failed one. Reads the API Deployment and
its ReplicaSets (read-only RBAC) and prints one line the dashboard parses:

  axoview_release change=<c> api=<tag> frontend=<tag> commit=<sha12> revision=<n> previous_api=<tag> ready=<a>/<d>

A failed sync also ends with reason=<r>[,<r>...] (no spaces; - when nothing
explains it), so CloudWatch says why, not only that it failed:
  api_image_not_set      the API still has the placeholder image (dev: Image
                         Updater has not pinned a release yet)
  api_pods:<Reason>      API pods waiting, e.g. ImagePullBackOff, CrashLoopBackOff
  smoke_test_failed      the in-cluster API smoke test (PostSync) failed
  frontend_publish_failed the S3/CloudFront publish (PostSync) failed

and one line per API pod, with the kubelet's own words for a failure:

  axoview_release_pod pod=<name> phase=<p> ready=<bool> restarts=<n> state=<s> last=<s> image=<tag> message=<text>

change is one of:
  rollout   the API moved to a new version in this sync
  rollback  the API moved back to a version it ran before (Kubernetes reuses
            that version's ReplicaSet and records revision-history on it)
  restart   new pods with the same version (config change, kubectl restart)
  unchanged the sync touched nothing in the API (still reports what runs)
  failed    the sync failed; api= is the version it tried to deploy
  current   the 6-hourly heartbeat (axoview-release-heartbeat): what runs now,
            so the dashboard's "running now" never goes empty

Only the Python standard library: no kubectl, no extra image.
"""

import json
import os
import ssl
import sys
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
API = "https://kubernetes.default.svc"
DEPLOYMENT = "axoview-api"
FRONTEND_JOB = "axoview-frontend-publish"
SMOKE_JOB = "axoview-api-smoke-test"
REVISION = "deployment.kubernetes.io/revision"
REVISION_HISTORY = "deployment.kubernetes.io/revision-history"
# A rollout finished within this window counts as part of this sync.
RECENT = timedelta(minutes=int(os.environ.get("RECENT_MINUTES", "20")))


def tag(image):
    """axoview-backend:dev-<sha> -> dev-<sha>; ...@sha256:<d> -> sha256:<d12>."""
    if not image:
        return "-"
    if "@sha256:" in image:
        return "sha256:" + image.split("@sha256:", 1)[1][:12]
    last = image.rsplit("/", 1)[-1]
    return last.split(":", 1)[1] if ":" in last else "latest"


def commit(tag_value):
    """dev-<40 hex> / master-<40 hex> -> the first 12 characters of the commit."""
    _, _, rest = tag_value.partition("-")
    return rest[:12] if len(rest) == 40 and all(c in "0123456789abcdef" for c in rest) else "-"


def api_image(pod_template):
    for container in pod_template.get("spec", {}).get("containers", []):
        if container.get("name") == "api":
            return container.get("image", "")
    return ""


def revision_of(obj):
    try:
        return int(obj.get("metadata", {}).get("annotations", {}).get(REVISION, "0"))
    except ValueError:
        return 0


def parse_time(value):
    try:
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None


def classify(mode, deployment, replicasets, now):
    """Return (change, current_rs, previous_rs) for the Deployment and its ReplicaSets."""
    if mode == "failed":
        return "failed", None, None
    revision = revision_of(deployment)
    owned = [rs for rs in replicasets if revision_of(rs) > 0]
    current = next((rs for rs in owned if revision_of(rs) == revision), None)
    older = [rs for rs in owned if revision_of(rs) < revision]
    previous = max(older, key=revision_of) if older else None

    progressing = next(
        (c for c in deployment.get("status", {}).get("conditions", []) if c.get("type") == "Progressing"), {}
    )
    finished = parse_time(progressing.get("lastUpdateTime"))
    recent = (
        progressing.get("reason") == "NewReplicaSetAvailable"
        and finished is not None
        and now - finished <= RECENT
        and current is not None
        and (now - (parse_time(current["metadata"].get("creationTimestamp")) or now) <= RECENT
             or REVISION_HISTORY in current["metadata"].get("annotations", {}))
    )
    if not recent:
        return "unchanged", current, previous
    if previous is None:
        return "rollout", current, previous  # first deploy of this Deployment
    if REVISION_HISTORY in current["metadata"].get("annotations", {}):
        return "rollback", current, previous
    if api_image(current.get("spec", {}).get("template", {})) == api_image(previous.get("spec", {}).get("template", {})):
        return "restart", current, previous
    return "rollout", current, previous


def report(mode, deployment, replicasets, frontend_job, now):
    change, _, previous = classify(mode, deployment, replicasets, now)
    if mode == "heartbeat":
        change = "current"
    api = tag(api_image(deployment.get("spec", {}).get("template", {})))
    previous_api = tag(api_image(previous.get("spec", {}).get("template", {}))) if previous else "-"
    frontend = "-"
    if frontend_job:
        for container in frontend_job.get("spec", {}).get("template", {}).get("spec", {}).get("initContainers", []):
            if container.get("name") == "extract":
                frontend = tag(container.get("image", ""))
    status = deployment.get("status", {})
    ready = f"{status.get('availableReplicas', 0)}/{deployment.get('spec', {}).get('replicas', 0)}"
    return (
        f"axoview_release change={change} api={api} frontend={frontend} commit={commit(api)} "
        f"revision={revision_of(deployment)} previous_api={previous_api} ready={ready}"
    )


def job_failed(job):
    return any(c.get("type") == "Failed" and c.get("status") == "True" for c in (job or {}).get("status", {}).get("conditions", []))


def failure_reasons(deployment, pods, smoke_job, frontend_job):
    """Why a sync failed, as comma-separated tokens without spaces ("-" if unknown)."""
    reasons = []
    if tag(api_image(deployment.get("spec", {}).get("template", {}))) == "latest":
        reasons.append("api_image_not_set")
    waiting = sorted({
        status["state"]["waiting"].get("reason", "Waiting")
        for pod in pods
        for status in pod.get("status", {}).get("containerStatuses", [])
        if status.get("state", {}).get("waiting")
    })
    reasons += [f"api_pods:{reason}" for reason in waiting if reason != "ContainerCreating"]
    if job_failed(smoke_job):
        reasons.append("smoke_test_failed")
    if job_failed(frontend_job):
        reasons.append("frontend_publish_failed")
    return ",".join(reason.replace(" ", "_") for reason in reasons) or "-"


def pod_lines(pods):
    """One axoview_release_pod line per API pod: state, restarts and why it is not running."""
    lines = []
    for pod in pods:
        status = pod.get("status", {})
        api = next((c for c in status.get("containerStatuses", []) if c.get("name") == "api"), {})
        state = api.get("state", {})
        if "waiting" in state:
            now, message = "waiting:" + state["waiting"].get("reason", "?"), state["waiting"].get("message", "")
        elif "terminated" in state:
            t = state["terminated"]
            now, message = f"terminated:{t.get('reason', '?')}/{t.get('exitCode', '?')}", t.get("message", "")
        elif "running" in state:
            now, message = "running", ""
        else:
            now = "none"
            message = next((c.get("message", "") for c in status.get("conditions", []) if c.get("status") == "False" and c.get("message")), "")
        last = api.get("lastState", {}).get("terminated")
        last_text = f"{last.get('reason', '?')}/{last.get('exitCode', '?')}" if last else "-"
        lines.append(
            f"axoview_release_pod pod={pod.get('metadata', {}).get('name', '?')} phase={status.get('phase', '?')} "
            f"ready={str(bool(api.get('ready'))).lower()} restarts={api.get('restartCount', 0)} state={now} last={last_text} "
            f"image={tag(api.get('image', ''))} message={' '.join(message.split())[:300] or '-'}"
        )
    return lines


def get(path, token, context):
    request = urllib.request.Request(API + path, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(request, context=context, timeout=10) as response:
        return json.load(response)


def main():
    mode = os.environ.get("REPORT_MODE", "completed")
    namespace = open(f"{SA}/namespace").read().strip()
    token = open(f"{SA}/token").read().strip()
    context = ssl.create_default_context(cafile=f"{SA}/ca.crt")

    deployment = get(f"/apis/apps/v1/namespaces/{namespace}/deployments/{DEPLOYMENT}", token, context)
    replicasets = [
        rs
        for rs in get(f"/apis/apps/v1/namespaces/{namespace}/replicasets?labelSelector=app%3D{DEPLOYMENT}", token, context)["items"]
        if any(o.get("kind") == "Deployment" and o.get("name") == DEPLOYMENT for o in rs["metadata"].get("ownerReferences", []))
    ]
    try:
        frontend_job = get(f"/apis/batch/v1/namespaces/{namespace}/jobs/{FRONTEND_JOB}", token, context)
    except urllib.error.HTTPError:
        frontend_job = None

    line = report(mode, deployment, replicasets, frontend_job, datetime.now(timezone.utc))
    if mode == "failed":
        try:
            pods = get(f"/api/v1/namespaces/{namespace}/pods?labelSelector=app%3D{DEPLOYMENT}", token, context)["items"]
        except urllib.error.HTTPError:
            pods = []
        try:
            smoke_job = get(f"/apis/batch/v1/namespaces/{namespace}/jobs/{SMOKE_JOB}", token, context)
        except urllib.error.HTTPError:
            smoke_job = None
        line += " reason=" + failure_reasons(deployment, pods, smoke_job, frontend_job)
        line = "\n".join([line] + pod_lines(pods))
    print(line, flush=True)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:  # never fail the sync because reporting failed
        print(f"axoview_release_error {type(error).__name__}: {error}", file=sys.stderr, flush=True)
