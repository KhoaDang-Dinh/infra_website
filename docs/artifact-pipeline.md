# Axoview release images

The registry is the contract between `KhoaDang-Dinh/axoview` and this repository.
Axoview builds and pushes images; everything after that (which image runs where,
promotion, rollback) is Git in this repository, applied by Argo CD
([gitops.md](gitops.md)).

## The contract

| Image | Built from (axoview) | Content |
|---|---|---|
| `<account>.dkr.ecr.<region>.amazonaws.com/axoview-backend:<tag>` | `Dockerfile.backend` | the API, port 3001, `/healthz` |
| `<account>.dkr.ecr.<region>.amazonaws.com/axoview-frontend:<tag>` | `Dockerfile`, target `frontend` | the static build under `/site` (busybox base, for `cp`) |

- `<tag>` is `<branch>-<git sha>`, branch `dev` or `master`, 40-character SHA.
- Both repositories have **immutable tags** and scan on push, and keep images
  forever (`force_delete = false`, no lifecycle expiry), so a pin in Git always
  resolves, including after an environment is destroyed and rebuilt.
- A release is both images with the same tag. Image Updater tracks each image's
  newest `dev-*`/`master-*` tag; prod promotion refuses a pair from different commits.

## Who can push

`envs/bootstrap/artifacts` creates the role `axoview-image-publisher` and publishes its ARN
and both repository names in SSM:

```text
/axoview/bootstrap/image_publisher_role_arn
/axoview/bootstrap/ecr_repository            axoview-backend
/axoview/bootstrap/ecr_frontend_repository   axoview-frontend
```

- **Permissions:** ECR push to `axoview-backend` and `axoview-frontend`, nothing else.
- **Trust:** principals of this AWS account. Axoview's self-hosted runner has
  PowerUserAccess, reads the three parameters and assumes the role for each push.
  Trusting the account adds no access (a PowerUser principal could push to ECR
  anyway); the role keeps pushes narrow and shows them as their own sessions in
  CloudTrail. Pin it to one runner by adding an `aws:PrincipalArn` condition.

Axoview's **Push images to ECR** workflow therefore needs only the runner and the
repository variable `AWS_REGION`. No AWS keys and no GitHub tokens are stored.

## Who can read

Only the dev cluster's Argo CD Image Updater (Pod Identity role
`axoview-dev-image-updater`, ECR read) to find new tags, and the EKS nodes to pull
images. Prod never looks for new images; it runs what `deploy/k8s/overlays/prod`
pins.

The deploy manifests travel the same way: CI publishes `deploy/k8s` to the
`axoview-deploy` repository and each cluster's Argo CD pulls it with a short-lived
token ([gitops.md](gitops.md)).

## Releasing

See [runbook.md, steps 5 and 6](runbook.md#5-release-axoview-to-dev).

The `releases/` prefix in the artifact bucket holds frontend builds and manifests from
the earlier pipeline; nothing reads it any more.
