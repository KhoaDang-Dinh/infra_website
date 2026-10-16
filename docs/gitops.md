# GitOps deploys with Argo CD

The Axoview API on EKS is deployed by Argo CD. Each environment's cluster runs its
own Argo CD, which syncs one path of this repository:

| Environment | Branch | Path |
|---|---|---|
| dev | `dev` | `deploy/k8s/overlays/dev` |
| prod | `main` | `deploy/k8s/overlays/prod` |

The frontend (S3 + CloudFront) and the infrastructure (Terraform) stay in GitHub
Actions: Argo CD only manages objects inside a cluster.

## Release flow

```text
Axoview: Actions -> "Publish AWS release" (manual, from dev or master)
  waits for CI Gate + Docker Gate on that commit
  -> infra_website "Publish Axoview artifacts" (dev -> dev, master -> main)
       builds once: s3://<artifacts>/releases/<sha>/frontend/, ECR axoview-backend:<sha>,
       release-manifest.json with the image digest
       -> (deploy=true) "Deploy Axoview release"
            CD gate (manifest, ECR digest, prod needs the dev promotion record)
            set-k8s-release.sh pins overlays/<env> to <ecr-repo>@<digest>; commit + push
            argocd-bootstrap.sh: runtime ConfigMap from SSM, Argo CD, repo key, Application
            argocd-wait.sh: Synced + Healthy + PostSync smoke test passed + live image = digest
            frontend to S3, CloudFront invalidation        <- only after the API is live
            releases/<sha>/promotions/<env>.json
```

Publish and deploy can also be run by hand from infra_website's Actions tab, as before.

**Roll back** by deploying an older release SHA with *Deploy Axoview release*, or by
reverting the `deploy(<env>): axoview <sha>` commit (Argo CD syncs the revert; the
frontend then needs a deploy of the matching SHA).

**Do not** `kubectl apply`/`edit` the axoview namespace: Argo CD self-heal puts Git's
version back. The HPA's replica count is the exception (ignored on purpose).

## What lives where

| Thing | Source | Why |
|---|---|---|
| Deployment, Service (NodePort 30080), HPA, smoke-test hook | `deploy/k8s/base` (Git) | the workload |
| Image digest + release SHA | `deploy/k8s/overlays/<env>` (Git, written by the deploy) | the release |
| `axoview-runtime-config` ConfigMap | SSM `/axoview/<env>/deployment/*` (Terraform outputs) | Cognito IDs and bucket names change on every rebuild, so they must not be pinned in Git |
| Argo CD | Helm chart `argo-cd` 10.10.5 (Argo CD v3.5.5), values in `deploy/k8s/argocd/values.yaml` | installed by the deploy, not Terraform |
| Repository access | GitHub secret `ARGOCD_REPO_SSH_KEY` -> Secret `argocd/infra-website-repo` | survives environment destroys |

## Destroy safety

Argo CD can block `terraform destroy` in two ways; both are designed out:

1. **Finalizers.** Argo CD and the Application are not in Terraform state (no Helm or
   Kubernetes provider), and the Application has no `resources-finalizer`, so nothing
   waits on the Argo CD controller while the cluster is deleted.
2. **AWS resources made from inside the cluster.** An Ingress, Gateway, `type:
   LoadBalancer` Service or PVC makes a controller create load balancers, security
   groups or volumes Terraform does not know about; the VPC delete then fails.
   - `check-k8s-manifests.sh` rejects them in every overlay (PR check *Kubernetes
     manifests check*, and again before each deploy commit).
   - The destroy workflows run `check-cluster-leftovers.sh` before planning and stop
     if such load balancers or security groups exist (EBS volumes only warn).

`deploy/k8s/ingress.yaml.tpl` is an old, unused AWS Load Balancer Controller Ingress. It
is not part of any overlay; adding it to one would fail both checks above.

After a destroy and re-apply, the next *Deploy Axoview release* reinstalls Argo CD and
the Application, which redeploy the digest pinned in Git. ECR images are kept
(`force_delete = false`, no lifecycle expiry), so that digest still exists.

## One-time setup

1. **Deploy key for Argo CD** (read-only):
   ```bash
   ssh-keygen -t ed25519 -N "" -C argocd-infra-website -f argocd-infra-website
   ```
   - infra_website -> Settings -> Deploy keys -> add `argocd-infra-website.pub`,
     **without** write access.
   - infra_website -> Settings -> Secrets and variables -> Actions -> repository
     secret `ARGOCD_REPO_SSH_KEY` = contents of `argocd-infra-website`.
   - Delete both local files.
2. **Dispatch token for the Axoview button**: a fine-grained personal access token with
   access to `KhoaDang-Dinh/infra_website` only, permission *Actions: read and write*.
   Store it in the axoview repository as the Actions secret `INFRA_DISPATCH_TOKEN`.
3. The deploy commits with `GITHUB_TOKEN`. If you later protect `dev`/`main`, allow
   `github-actions[bot]` to push, or the overlay commit fails.

## Operating Argo CD

```bash
aws eks update-kubeconfig --name <cluster> --region <region>
kubectl -n argocd get application axoview                     # sync / health
kubectl -n argocd port-forward svc/argocd-server 8080:80      # UI on http://localhost:8080
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

Upgrade Argo CD by changing `ARGOCD_CHART_VERSION` in
`.github/scripts/argocd-bootstrap.sh`; the next deploy applies it.
