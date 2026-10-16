# GitOps deploys with Argo CD

Each environment's cluster deploys itself from this repository with Argo CD:

| Environment | Branch | Path | What changes it |
|---|---|---|---|
| dev | `dev` | `deploy/k8s/overlays/dev` | Argo CD Image Updater, when Axoview pushes new images to ECR |
| prod | `main` | `deploy/k8s/overlays/prod` | a **Promote dev to prod** pull request you merge |

Axoview only pushes images ([artifact-pipeline.md](artifact-pipeline.md)). There is no
deploy workflow and no GitHub-to-GitHub call: the registry is the interface, Git is the
record of what runs, and Argo CD applies it.

## Release flow

```text
axoview: Actions -> "Push images to ECR" (manual, dev or master)
  CI Gate + Docker Gate green -> ECR axoview-backend:<branch>-<sha>, axoview-frontend:<branch>-<sha>

dev cluster:
  Image Updater (every ~2 min): newest dev-*/master-* tag of each image
    -> commits images: to deploy/k8s/overlays/dev on dev
  Argo CD syncs the commit:
    API Deployment rollout (HPA keeps its replica count)
    PostSync wave 0: smoke test  GET /healthz (ok: true), /api/config (serverStorage: false)
    PostSync wave 1: frontend    copy /site from the frontend image -> S3, invalidate CloudFront

prod:
  infra Actions -> "Promote dev to prod" (from main)
    requires dev to run one master-<sha> release (both images, same commit)
    -> PR to main pinning deploy/k8s/overlays/prod to exactly those tags
  merge -> Argo CD in prod syncs it, same order
```

**Roll back** prod by reverting the promotion PR. Dev always follows the newest
release image, so roll dev forward: revert the bad change in Axoview and push images
again (a new commit, so new tags). Reverting Image Updater's commit alone does not
stick, because it re-pins the newest tag on its next pass.

**Do not** `kubectl apply`/`edit` the axoview namespace: Argo CD self-heal puts Git's
version back. The HPA's replica count is the exception (ignored on purpose).

## What lives where

| Thing | Source | Why |
|---|---|---|
| Deployment, Service (NodePort 30080), HPA, smoke-test and frontend-publish Jobs | `deploy/k8s/base` (Git) | the workload |
| Image pins | `deploy/k8s/overlays/<env>` (Git) | the release |
| `axoview-runtime-config`, `axoview-frontend-config` ConfigMaps | SSM `/axoview/<env>/deployment/*` (Terraform outputs) | Cognito IDs, bucket and distribution change on every rebuild, so they must not be pinned in Git |
| Argo CD | chart `argo-cd` 10.10.5 (v3.5.5), `deploy/k8s/argocd/values.yaml` | installed by Apply infrastructure's **argocd** job |
| Image Updater (dev only) | chart `argocd-image-updater` 1.3.2 (v1.3.1), `deploy/k8s/argocd/image-updater-values.yaml` | same |
| AWS access in the cluster | Pod Identity roles `axoview-<env>-image-updater` (ECR read), `axoview-<env>-frontend-publisher` (bucket + invalidation), `modules/environment/gitops.tf` | no stored AWS keys |
| Git access | Secrets Manager `axoview/gitops/argocd-repo-key` (read) and `axoview/gitops/image-updater-key` (write, dev only), read by the deployer role | no keys in GitHub; survive environment destroys |

Versions are pinned in `.github/scripts/argocd-bootstrap.sh`; the next Apply
infrastructure upgrades them.

## When the cluster is (re)built

Apply infrastructure's last job, **argocd**, runs `argocd-bootstrap.sh` with the deployer
role. It is idempotent: it writes the ConfigMaps from SSM (restarting the API when
they changed), installs or upgrades Argo CD and, in dev, Image Updater with its ECR
login script, and creates the Application. After a destroy and re-apply, Argo CD
redeploys the pins already in Git, and the frontend Job republishes the frontend
into the new bucket.

Prod's Application is only created once `overlays/prod` is pinned to a master
release, so prod never deploys placeholders. After merging the first promotion PR,
run Apply infrastructure for prod once.

## Destroy safety

Argo CD can block `terraform destroy` in three ways; all are designed out:

1. **Finalizers.** Argo CD, Image Updater and the Application are not in Terraform
   state (no Helm or Kubernetes provider), and the Application has no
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
step deletes them with the others; their associations are Terraform resources and
go with the cluster. **Destroy shared infrastructure** deletes the two deploy-key
secrets at once (no recovery window, so a rebuild can reuse the names): after
rebuilding the foundation, put the keys again (One-time setup, step 1).
`deploy/k8s/ingress.yaml.tpl` is an old, unused AWS Load Balancer Controller Ingress;
it is not part of any overlay, and adding it to one would fail both checks.

## One-time setup

No GitHub secrets are involved on either side.

1. **Deploy keys, stored in AWS Secrets Manager.** Bootstrap creates two empty
   secrets, `axoview/gitops/argocd-repo-key` and `axoview/gitops/image-updater-key`
   (output `gitops_secret_names`); only the deployer roles can read them.
   ```bash
   ssh-keygen -t ed25519 -N "" -C argocd-read -f argocd-read
   ssh-keygen -t ed25519 -N "" -C image-updater-write -f image-updater-write
   aws secretsmanager put-secret-value --secret-id axoview/gitops/argocd-repo-key --secret-string file://argocd-read
   aws secretsmanager put-secret-value --secret-id axoview/gitops/image-updater-key --secret-string file://image-updater-write
   ```
   Then on infra_website, Settings -> Deploy keys: add `argocd-read.pub` **without**
   write access and `image-updater-write.pub` **with** write access (only the dev
   cluster gets it, and it only commits to `deploy/k8s/overlays/dev` on `dev`).
   Delete the four local files. To rotate a key, repeat for that key and re-run
   Apply infrastructure.
2. **Axoview**: the repository variable `AWS_REGION`, and its self-hosted runner
   (PowerUserAccess) online. The runner reads the push role and repository names from
   SSM `/axoview/bootstrap/*` and assumes the role; nothing else to configure.
3. **Promotion PRs**: allow GitHub Actions to create pull requests (Settings ->
   Actions -> General -> Workflow permissions). Without it, the workflow pushes the
   branch and prints a link to open the PR yourself.
4. If you later protect `dev`, allow the Image Updater deploy key to push to it.

## Operating Argo CD

```bash
aws eks update-kubeconfig --name <cluster> --region <region>
kubectl -n argocd get application axoview                     # sync / health
kubectl -n argocd get imageupdater axoview -o yaml            # dev: last images seen
kubectl -n argocd logs deploy/argocd-image-updater            # dev: ECR / Git activity
kubectl -n argocd port-forward svc/argocd-server 8080:80      # UI on http://localhost:8080
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```
