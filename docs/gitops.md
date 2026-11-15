# GitOps deploys with Argo CD

Each environment's cluster runs its own Argo CD, and nothing in the setup uses a
key: not in GitHub, not in AWS, not in the cluster.

| Environment | Argo CD pulls | Images come from |
|---|---|---|
| dev | `<registry>/axoview-deploy:dev` (published from the `dev` branch) | Argo CD Image Updater, set on the dev Application |
| prod | `<registry>/axoview-deploy:prod` (published from `main` once pinned) | `deploy/k8s/overlays/prod`, changed only by a **Promote dev to prod** PR |

Git (`deploy/k8s`) stays the source; CI publishes it to ECR as an OCI artifact,
and Argo CD reads it from there with a 12-hour ECR token minted inside the
cluster through Pod Identity. Axoview only pushes images
([artifact-pipeline.md](artifact-pipeline.md)).

## Release flow

```text
axoview: Actions -> "Push images to ECR" (manual, dev or master)
  -> ECR axoview-backend:<branch>-<sha>, axoview-frontend:<branch>-<sha>

dev cluster:
  Image Updater (every ~2 min): newest dev-*/master-* tag of each image
    -> sets it on the dev Application (spec.source.kustomize.images)
  Argo CD syncs:
    API Deployment rollout (HPA keeps its replica count)
    PostSync wave 0: smoke test  GET /healthz (ok: true), /api/config (serverStorage: false)
    PostSync wave 1: frontend    copy /site from the frontend image -> S3, invalidate CloudFront

prod:
  infra Actions -> "Promote dev to prod" (from main)
    reads the dev Application: must be Synced + Healthy, last sync (smoke test) succeeded,
    images one master-<sha> release -> PR to main pinning deploy/k8s/overlays/prod
  merge -> "Publish deploy bundle" pushes axoview-deploy:prod -> Argo CD in prod syncs, same order
```

Changes to `deploy/k8s` itself (base manifests, overlays) reach a cluster the same
way: a push to `dev` or `main` runs **Publish deploy bundle**, and that
environment's Argo CD picks the new bundle up within a few minutes. Every publish
is also kept as `<env>-<git sha>` in ECR.

**Roll back** prod by reverting the promotion PR (the revert republishes the bundle).
Dev always follows the newest release image, so roll dev forward: revert the change in
Axoview and push images again.

**Do not** `kubectl apply`/`edit` the axoview namespace: Argo CD self-heal puts the
bundle's version back. The HPA's replica count is the exception (ignored on purpose).

## What lives where

| Thing | Source | Why |
|---|---|---|
| Deployment, Service (ClusterIP), HPA, smoke-test and frontend-publish Jobs | `deploy/k8s/base` | the workload |
| ALB targets | Terraform target group `axoview-<env>-api-pods` (IP targets, least outstanding requests) + TargetGroupBinding `axoview/axoview-api` and the AWS Load Balancer Controller (chart 3.6.0, `deploy/k8s/argocd/lb-controller-values.yaml`), both from `argocd-bootstrap.sh` | each request goes to the API pod with the fewest in flight; the controller can only (de)register targets |
| Prod image pins | `deploy/k8s/overlays/prod` (Git, via promotion PR) | the prod release |
| Dev image pins | the dev Application, written by Image Updater | follows ECR; re-pinned after a rebuild |
| Deploy bundles | ECR `axoview-deploy` (`dev`, `prod` move; `<env>-<sha>` kept) | what Argo CD pulls |
| `axoview-runtime-config`, `axoview-frontend-config` ConfigMaps | SSM `/axoview/<env>/deployment/*` (Terraform outputs) | Cognito IDs, bucket and distribution change on every rebuild |
| Sign-in and cloud workspaces (`AUTH_MODE=cognito`, S3/DynamoDB storage, realtime sync) | `axoview-runtime-config`, switched by `ACCOUNTS` in `argocd-bootstrap.sh`: on in both environments unless the repository variable `PROD_ACCOUNTS` / `DEV_ACCOUNTS` is `off` | builds before `master-6987277` reject `AUTH_MODE=cognito`: set `PROD_ACCOUNTS=off` before rolling prod back to one |
| Autosave delay (`AUTOSAVE_DELAY_MS`: how long after the last edit a diagram is saved, and when a live session's server snapshot is taken) | `axoview-runtime-config`, from the repository variable `DEV_AUTOSAVE_DELAY_MS` / `PROD_AUTOSAVE_DELAY_MS` in milliseconds, 250 to 30000 (`1500` = 1.5 s); unset = 1.5 s. Any other value fails the deploy (`bootstrap/ai-settings.sh`) | needs an Axoview build with `src/autosaveDelay.js`; older builds ignore it |
| AI assistant (Axoview chat widget) | `axoview-runtime-config`, switched by `AI_ASSISTANT` and `AI_DIAGRAM_CONTEXT` (`.github/scripts/deploy/bootstrap/ai-settings.sh`). `AI_ASSISTANT`: `on` (signed-in users) for dev, `off` for prod, unless the repository variable `DEV_AI_ASSISTANT` / `PROD_AI_ASSISTANT` says `on`, `off` or (dev only) `guests`. `AI_DIAGRAM_CONTEXT` ("Include this page": the assistant suggests changes to the open page, never edits): `on` for dev, `off` for prod, unless `DEV_AI_DIAGRAM_CONTEXT` / `PROD_AI_DIAGRAM_CONTEXT` says otherwise | every `AI_*` flag is written explicitly; `AI_CHAT_ENABLED`, `AI_GUEST_ENABLED` (for `guests`) and `AI_DIAGRAM_CONTEXT_ENABLED` (only with live chat) can be true, `AI_MCP_ENABLED` and `AI_AGENT_WRITE_ENABLED` follow `AI_AGENTS` (`DEV_AI_AGENTS` / `PROD_AI_AGENTS`: on for dev, off for prod unless set; agent writes also need page suggestions), RAG stays `false` until its stage ships ([docs/ai/README.md](ai/README.md)). Live model answers also need `AI_BEDROCK_MODEL_ID`, `AI_GUARDRAIL_ID` and `AI_GUARDRAIL_VERSION`, which exist only when Terraform's `ai_nova_enabled` is on (repository variable `DEV_AI_NOVA_ENABLED` / `PROD_AI_NOVA_ENABLED`); without them the assistant is a mock preview. The API restarts once when it changes |
| Prod autoscaling and pod size | `deploy/k8s/overlays/prod/patch-hpa.yaml`, `patch-api-resources.yaml` (kept by `write-overlay.sh` on every promotion): 2-6 pods, up when CPU or memory averages 90% of the request, down after 5 minutes below 65% | dev keeps the base HPA (2-6, CPU 60%) |
| Public docs index (the user manual as vectors for the assistant and MCP) | `deploy/k8s/base/docs-index.yaml`: PostSync Job (wave 2) running the API image's `src/cli/index-manual.js` as `axoview-docs-indexer` (Pod Identity role `axoview-<env>-docs-indexer`, `modules/ai/docs_search.tf`); index names from SSM via `axoview-runtime-config` | re-embeds only changed sections, logs one `axoview_docs_index` line (result ok, skipped or failed), always exits 0 (search falls back to keywords), skips without an index or with an older API image |
| Release tracking (rollout, rollback, restart, failed sync, running version) | `deploy/k8s/base/release-report.yaml` + `.py`: PostSync and SyncFail hooks plus a 6-hourly heartbeat log one `axoview_release` line each; a failed sync adds `reason=` (`api_image_not_set`, `api_pods:<reason>`, `smoke_test_failed`, `frontend_publish_failed`). Each line also carries `at=` (the time in `DISPLAY_UTC_OFFSET`, +07:00) and the image's pull request, `pr=` and `title=`: from the API's `/healthz` (axoview's "Push images to ECR" bakes the commit, PR and title into the backend image; `/healthz` returns them only to in-cluster callers), else from the commit on the public GitHub API for images built before that. The `<cluster>-observability` CloudWatch dashboard shows "Running now", the history, releases per day and "Failed syncs and why", with the PR title next to each image; its graphs use the same zone (`display_utc_offset`) | read-only RBAC, logs only, no AWS access; in-cluster HTTP to `axoview-api`, outbound HTTPS to api.github.com only as a fallback, no token |
| Argo CD | chart `argo-cd` 10.10.5 (v3.5.5), `deploy/k8s/argocd/values.yaml` | installed by Apply infrastructure's **argocd** job |
| Image Updater (dev only) | chart `argocd-image-updater` 1.3.2 (v1.3.1), `deploy/k8s/argocd/image-updater-values.yaml` | same |
| Registry access for Argo CD | CronJob `argocd/argocd-ecr-token`, every 6 h, Pod Identity role `axoview-<env>-argocd-ecr` (read `axoview-deploy` only) | short-lived token, nothing stored |
| Other AWS access in the cluster | Pod Identity roles `axoview-<env>-image-updater` (ECR read), `axoview-<env>-frontend-publisher` (bucket + invalidation), `modules/gitops/gitops.tf` | no stored AWS keys |

Versions are pinned in `.github/scripts/deploy/argocd-bootstrap.sh`; the next Apply
infrastructure upgrades them.

## When the cluster is (re)built

Apply infrastructure publishes the environment's bundle (apply job, Terraform role)
and then runs `argocd-bootstrap.sh` in its **argocd** job (deployer role). That is
idempotent: ConfigMaps from SSM (restarting the API when they changed), Argo CD,
the ECR-token CronJob (run once immediately), Image Updater in dev, and the
Application. After a destroy and re-apply, prod comes back on the pins in Git; dev
starts on the newest `dev-<sha>`/`master-<sha>` release in ECR (the job sets it once,
so the first sync never runs on the placeholder images) and Image Updater keeps it
current from there. The frontend Job republishes the frontend into the new bucket
either way.

The job then **waits for Argo CD** (up to 15 minutes, `ARGO_WAIT_SECONDS`) and ends
with one line: `Deployed: sync=… health=… operation=… images=…`, or an error. On a
failed or stuck sync it fails, and its warnings say why: Argo CD's operation
message, the resources and hooks that did not sync, the API pods' state (for
example `ImagePullBackOff`), the last log lines of failed Jobs (smoke test,
frontend publish), recent warning events and, in dev, Image Updater errors. A sync
that failed before the run and that Argo CD is not retrying is started once more.

`argocd-bootstrap.sh` holds the inputs, pinned versions and shared helpers; each
step is a file in `.github/scripts/deploy/bootstrap/` (`10-config.sh` … `70-wait-for-sync.sh`),
sourced in the order the script lists them. An unexpected failure names the file
and line. **Script tests** (on PRs that touch `.github/scripts`) shellchecks them as
one program and runs `.github/scripts/deploy/tests/argocd-bootstrap/run.sh`: the Application
and sync-wait stages against stubbed `kubectl` and `aws`, one case per outcome above
(first dev deploy, failed sync, old failure, refresh not yet processed, degraded,
no image, unpinned prod). Run it locally the same way; `SHOW=1` prints each case's
output and calls.

Prod's Application is only created once `overlays/prod` is pinned to a master
release, so prod never deploys placeholders. After merging the first promotion PR,
run Apply infrastructure for prod once.

## Cluster observability

Each EKS environment sends container logs and Container Insights metrics to
CloudWatch. Terraform creates a separate CloudWatch dashboard for each cluster. The CloudWatch
Observability add-on sends each cluster's logs to its own application log group:

| Environment | CloudWatch dashboard | Application log group |
|---|---|---|
| dev | <cluster-name>-observability | /aws/containerinsights/<cluster-name>/application |
| prod | <cluster-name>-observability | /aws/containerinsights/<cluster-name>/application |

The dashboard shows node CPU and memory, Axoview and Argo CD container restart
metrics, and recent Axoview/Argo CD container logs. Open CloudWatch → Dashboards
in the AWS account and Region used by that environment's infrastructure
deployment. Each cluster has its own dashboard.

Terraform owns the four Container Insights log groups (`modules/cluster/logs.tf`):
`application` keeps 30 days (`application_log_retention_days`), `dataplane`, `host` and
`performance` keep 7 (`platform_log_retention_days`; the metrics derived from them are kept by
CloudWatch Metrics regardless). Groups created earlier by the add-on are adopted on the next apply
(`pre-apply-migrations.sh`), and they are kept when an environment is destroyed.

Argo CD application sync and health remain available directly from Argo CD:

```bash
aws eks update-kubeconfig --name <cluster> --region <region>
kubectl -n argocd get applications
kubectl -n argocd get application axoview -o wide
```

The dashboard covers Argo CD pod health and container logs. Application sync
and health are not currently exported as CloudWatch metrics.

kubectl can show the exact running image references:

```bash
kubectl get pods -A -o custom-columns='NAMESPACE:.metadata.namespace,POD:.metadata.name,CONTAINERS:.spec.containers[*].name,IMAGES:.spec.containers[*].image'
```

## Destroy safety

Argo CD can block `terraform destroy` in three ways; all are designed out:

1. **Finalizers.** Argo CD, Image Updater, the CronJob and the Application are not in
   Terraform state (no Helm or Kubernetes provider), and the Application has no
   `resources-finalizer`, so nothing waits on a controller while the cluster is deleted.
2. **AWS resources made from inside the cluster.** An Ingress, Gateway, `type:
   LoadBalancer` Service or PVC makes a controller create load balancers, security
   groups or volumes Terraform does not know about; the VPC delete then fails.
   - `check-k8s-manifests.sh` rejects them in every overlay (PR check *Kubernetes
     manifests check*, and again when promotion writes prod).
   - The destroy workflows run `check-cluster-leftovers.sh` before planning and stop
     if such load balancers or security groups exist (EBS volumes only warn).
3. **Writes into Terraform's resources while the destroy runs.** Argo CD keeps
   running until the cluster is deleted, about ten minutes into the destroy, and any
   sync re-runs the frontend Job, refilling the frontend bucket after the workflow
   emptied it. That bucket is disposable, so it has `force_destroy = true`; the data
   bucket is still guarded.

The Pod Identity roles are named `axoview-<env>-*`, so the destroy workflows' role
step deletes them with the others; their associations are Terraform resources and go
with the cluster. The `axoview-deploy` repository is shared foundation: environment
destroys leave it, **Destroy shared infrastructure** empties and deletes it.
`deploy/k8s/ingress.yaml.tpl` is an old, unused AWS Load Balancer Controller Ingress;
it is not part of any overlay, and adding it to one would fail both checks.

## One-time setup

There are no keys to create. What remains:

1. **Axoview**: the repository variable `AWS_REGION`, and its self-hosted runner
   (PowerUserAccess) online.
2. **Promotion PRs**: allow GitHub Actions to create pull requests (Settings ->
   Actions -> General -> Workflow permissions). Without it, the workflow pushes the
   branch and prints a link to open the PR yourself.

If you created infra_website deploy keys for an earlier version of this setup, delete
them under Settings -> Deploy keys; nothing uses them.

## Operating Argo CD

```bash
aws eks update-kubeconfig --name <cluster> --region <region>
kubectl -n argocd get application axoview                     # sync / health
kubectl -n argocd get application axoview -o jsonpath='{.spec.source.kustomize.images}'   # dev pins
kubectl -n argocd logs deploy/argocd-image-updater            # dev: ECR activity
kubectl -n argocd get cronjob argocd-ecr-token               # registry token refresh (last run)
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```
