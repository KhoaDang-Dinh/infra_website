# Deployment runbook

## 0. Required self-hosted EC2 runner

AWS workflows in this project are intended to run on the trusted self-hosted EC2 GitHub runner.

Before deployment:

1. register the EC2 instance as a GitHub self-hosted runner;
2. attach the bootstrap-capable EC2 instance profile;
3. install the AWS CLI, Terraform, Docker, jq, git, Node.js, and kubectl as required by the workflows;
4. make sure the runner is online in GitHub Actions.

The EC2 instance profile builds and tears down the shared **foundation** (bootstrap,
then global DNS) and reads SSM discovery data. Environment and application changes
then switch to GitHub OIDC roles.

## 1. Configure operator inputs

Set these GitHub repository variables:

```text
AWS_REGION=ap-southeast-1
ROOT_DOMAIN=example.com
DEV_ALLOWED_IPV4_CIDRS_JSON=["203.0.113.10/32"]
```

`DEV_ALLOWED_IPV4_CIDRS_JSON` is the user's/browser's public egress CIDR. It is not the self-hosted runner IP unless that runner is intentionally the browser/client.

Optional `ACCESS_CONTROL_MODE=OFF` turns that allowlist off (dev becomes public); `ON` or unset keeps it. Re-run Apply infrastructure for dev after changing it.

Also set `TF_CONFIG_S3_URI` to a bucket you own (e.g. `s3://my-config-bucket/axoview`). Bootstrap keeps its
Terraform state and completion marker there, and the bucket can also hold your tfvars files; see
[bootstrap.md](bootstrap.md#bootstrap-state-and-completion-marker).

## 2. Foundation: bootstrap and global DNS

You do not run these by hand. Every **Apply infrastructure** run starts with the step
**Build foundation (bootstrap, global DNS)**, which runs `.github/scripts/terraform/foundation.sh apply`
as the EC2 instance profile, before any OIDC role is assumed. It builds two layers, in order:

| Layer | Code | State (in your `TF_CONFIG_S3_URI` bucket) | Marker |
|---|---|---|---|
| 1. bootstrap | `envs/bootstrap/artifacts` | `bootstrap/artifacts/terraform.tfstate` | `bootstrap/complete.json` |
| 2. global DNS | `envs/global/dns` | `bootstrap/global-dns/terraform.tfstate` | `bootstrap/global-dns.complete.json` |

Each layer is skipped when its marker matches the current code (and, for global DNS, the
`root_domain` and `ROUTE53_ZONE_ID` it was built with) and its SSM contract exists.
Otherwise it is built the first time, repaired, or re-applied (changes from `dev` only).

**Bootstrap** creates the GitHub OIDC trust and roles, the state and artifact buckets and
ECR, and publishes generated names and role ARNs under `/axoview/bootstrap/*` in SSM. Do not
copy those into GitHub variables. An existing `token.actions.githubusercontent.com` OIDC
provider is reused, never duplicated.

**Global DNS** publishes the zone ID to SSM (`/axoview/global/route53_zone_id`); the dev
and prod stacks look the zone up by that ID, never by name. `root_domain` comes from
`ROOT_DOMAIN`, or from `root_domain` in an optional `<TF_CONFIG_S3_URI>/global.tfvars`.

- **The domain already has a public hosted zone:** it is adopted, not duplicated.
  Terraform only references it and never deletes it. When several zones share the
  name, the one the domain is delegated to (checked against public DNS) wins, or the
  one named by the optional GitHub variable `ROUTE53_ZONE_ID`.
- **An earlier run created a duplicate:** it is deleted only if Terraform created it,
  it still holds only NS/SOA records, and public DNS (or `ROUTE53_ZONE_ID`) confirms
  the other zone is the delegated one. Otherwise the run stops and asks for `ROUTE53_ZONE_ID`.
- **No zone yet:** Terraform creates one (with `prevent_destroy`). The step prints the
  nameservers; set those four at the registrar.
- Global state kept by earlier versions in the state bucket (`global/dns/terraform.tfstate`)
  is moved to the config bucket automatically on the first run.

## 4. Create dev

Merge the full-system infrastructure into `dev`.

From `dev`, run **Apply infrastructure** with target `dev`.

`dev` is the early stage for **every** infrastructure change, including the foundation
(bootstrap: GitHub OIDC trust, the Terraform and deployer roles, the artifact bucket and
ECR; global DNS: the hosted zone and its contract). The foundation is shared by dev and
prod, so:

1. Merge the change into `dev`.
2. Run **Apply infrastructure** (target `dev`) from `dev`. If `envs/bootstrap/artifacts`,
   `envs/global/dns` or `ROOT_DOMAIN` changed, this run re-applies that foundation layer first
   (the EC2 role needs the bootstrap policy for that run), then the dev stack.
3. Check the run: **Show OIDC claims and role trust** must say `sub matches the
   trust policy`, and the dev site must pass its smoke checks.
4. Only then promote `dev` to `main` (step 7).

Runs from `main` never re-apply foundation code. When `main` differs from what `dev`
applied they print a warning and keep what is deployed; when a layer is broken they stop
and ask for a repair from `dev`. Only a layer's very first build may start from `main`.

The dev stack creates:

- `dev.<domain>` CloudFront distribution protected by WAF IP allowlist;
- private frontend S3;
- public ALB reachable only from CloudFront;
- private two-AZ EKS worker subnets, in Availability Zones that need no opt-in (Local Zones are never picked);
- Spot managed node group;
- S3/DynamoDB app data resources;
- Cognito dev pool/client;
- Pod Identity roles;
- CloudWatch observability.

## 5. Release Axoview to dev

One-time: set `AWS_REGION` in the Axoview repository. No keys are involved
([gitops.md, One-time setup](gitops.md#one-time-setup)).

In the Axoview repository, run **Push images to ECR** from `dev` (or `master`). It
waits for the commit's CI Gate and Docker Gate, then pushes
`axoview-backend:<branch>-<sha>` and `axoview-frontend:<branch>-<sha>`.

Nothing else to run. Within a few minutes Argo CD Image Updater sets the new tags on
the dev Application, and Argo CD:

- rolls out the API and waits for it to be healthy;
- runs the in-cluster smoke test (`/healthz`, `/api/config`; the ALB only accepts
  CloudFront, so this cannot run from outside);
- only then publishes the frontend to the dev bucket and invalidates CloudFront.

Watch it with `kubectl -n argocd get application axoview` or the Argo CD UI
([gitops.md](gitops.md#operating-argo-cd)).

## 6. Promote to production

Prod runs only master releases that dev has already run.

1. Merge Axoview to `master` and run **Push images to ECR** from `master`; dev picks
   the `master-<sha>` images up like any other release.
2. When dev is good, run **Promote dev to prod** from infra `main`. It reads the dev
   Application and opens a pull request pinning `deploy/k8s/overlays/prod` to exactly
   what dev runs; it refuses unless dev is Synced and Healthy with its smoke test
   passed, and unless the images are one `master-<sha>` release.
3. Merging that PR is the production approval. The merge publishes the prod deploy
   bundle and Argo CD in the prod cluster syncs it (API, smoke test, then frontend).
   Roll back by reverting the PR.

The first time, prod has no Application yet: after merging the first promotion PR,
run **Apply infrastructure** from `main` (`target=prod`, `confirm_prod=PROD`) once;
its **argocd** job creates it.

## 7. Infrastructure changes to production

Merge the same infrastructure into `main` after dev has run it. Promote the whole
of `dev`, not single files: the `main` workflows, the bootstrap code and the trust
policies must match what dev ran, or prod runs repeat problems dev already fixed.

Only these branches may be merged into `main`: `dev`, `fix/*` and `hotfix/*` (fixes
that cannot wait), and `promote/prod-*` (promotion PRs). Features go to `dev` first.
`.github/scripts/release/check-main-source.sh` enforces it twice:

- **Main merge guard** fails on a pull request into `main` from any other branch.
  GitHub cannot make that check required on a free private repository, so it warns
  but does not block the merge button.
- **Publish deploy bundle** (on `main`) and **Apply infrastructure** (`target=prod`)
  check that the head of `main` came from a merged pull request from one of those
  branches, and stop otherwise (direct pushes included). A wrong merge can land on
  `main`, but it cannot reach prod until it is reverted.

Before the first prod run, check from `main` that the prod roles accept `main`:
**Apply infrastructure** (target `prod`) runs **Show OIDC claims and role trust**
before logging in; it must say `sub matches the trust policy`.

Run **Apply infrastructure** from `main` with:

```text
target=prod
confirm_prod=PROD
```

Its **argocd** job waits on the GitHub `prod` environment's protection rules (add
required reviewers there).

### Which Terraform config each run loads

| Run | Branch | Stack | Inputs (under `TF_CONFIG_S3_URI`) |
|---|---|---|---|
| Apply infrastructure, foundation step (any target) | `dev` (first build: any) | `envs/bootstrap/artifacts`, `envs/global/dns` | `root_domain` from `global.tfvars` if present, else `ROOT_DOMAIN`; saves `bootstrap/global-dns.tfvars.json` |
| Apply infrastructure, target `dev` | `dev` | `envs/dev` | `dev.tfvars` if present, else GitHub variables; saves `applied/dev.tfvars.json` |
| Apply infrastructure, target `prod` | `main` | `envs/prod` | `prod.tfvars` if present, else GitHub variables; saves `applied/prod.tfvars.json` |
| Destroy dev infrastructure | `dev` | `envs/dev` | `dev.tfvars`, else `applied/dev.tfvars.json`, else GitHub variables |
| Destroy prod infrastructure | `main` | `envs/prod` | `prod.tfvars`, else `applied/prod.tfvars.json`, else GitHub variables |
| Apply infrastructure, job **argocd** / Promote dev to prod | `dev` or `main` | none | none (SSM contract only) |

Nothing else runs Terraform against the environment stacks.

## 8. Smoke checks

```text
https://dev.<domain>/
https://dev.<domain>/app
https://dev.<domain>/api/config

https://<domain>/
https://<domain>/app
https://<domain>/api/config
```

The dev URLs are reachable only from the configured WAF allowlist.

## 9. Current security boundary

Cognito infrastructure exists, but Axoview does not yet validate Cognito JWTs. Do not treat the existence of the user pool as application authentication.

The current deployment also keeps server persistence off because the upstream filesystem adapter is not multi-pod safe.

The next Axoview application milestone is:

```text
Cognito PKCE frontend login
-> JWT verification
-> trusted UserContext
-> tenant-aware S3/DynamoDB adapter
-> conditional-version writes
-> OpenTelemetry instrumentation
```

## 10. Tear down

Teardown is the build in reverse. Each layer is destroyed by the identity that built it,
with the same state, backend and inputs the build used:

| Layer | Built by (Apply infrastructure) | Destroyed by | Destroy workflow |
|---|---|---|---|
| 1. bootstrap | EC2 instance profile (`foundation.sh apply`) | EC2 instance profile (`foundation.sh destroy`) | **Destroy shared infrastructure**, last |
| 2. global DNS | EC2 instance profile (`foundation.sh apply`) | EC2 instance profile (`foundation.sh destroy`) | **Destroy shared infrastructure**, first |
| 3. environments (`envs/dev`, `envs/prod`) | env Terraform role (OIDC) | env Terraform role (OIDC); its IAM roles by the EC2 instance profile | **Destroy dev / prod infrastructure** |

Build order is 1 → 2 → 3; destroy is 3 → 2 → 1, and each teardown refuses while a layer
built on top of it still has resources. All destroy workflows run on the self-hosted runner.

| | Dev | Prod | Shared |
|---|---|---|---|
| Workflow | **Destroy dev infrastructure** | **Destroy prod infrastructure** | **Destroy shared infrastructure** |
| Deletes | `envs/dev` | `envs/prod` | global DNS, then bootstrap (OIDC roles, runner-discovery policy, state bucket, artifact bucket, ECR, SSM contract) |
| Run from | `dev` | `main` | `main` |
| Confirmation | `DESTROY DEV` | `DESTROY PROD` | `DESTROY SHARED` |
| Gate | `dev` environment rules | `prod` environment rules | `prod` environment rules |
| Refuses when | app data exists (unless `allow_data_destroy`) | same | dev or prod still has resources; releases exist (unless `allow_release_artifacts_destroy`) |
| Inputs | `dev.tfvars`, else `applied/dev.tfvars.json`, else GitHub variables | same for prod | what the last foundation build recorded (`bootstrap/global-dns.tfvars.json`) |
| Identity | dev Terraform role (OIDC), then the EC2 instance profile deletes the `axoview-dev-*` IAM roles | prod Terraform role (OIDC), then the EC2 instance profile deletes the `axoview-prod-*` IAM roles | EC2 instance profile only (no OIDC) |

Dev and prod destroy run in two phases. Terraform, as the environment's OIDC role,
destroys everything except the IAM roles (their policy attachments included). Then the
EC2 instance profile deletes the `axoview-<env>-*` roles that the state still tracks,
and the workflow removes them from the state. The EC2 role needs the
`DeleteEnvironmentRoles` and `ReleaseEnvironmentRolesFromEksInstanceProfiles` statements of the
runner bootstrap policy for this. If a run stops after the first phase, re-run it:
with only roles left, it goes straight to the second phase.

The prod workflow switches off the ALB's deletion protection only after the
confirmation, data check and a deletes-only destroy plan have all passed. If the
destroy then fails partway, re-run it; the protection stays off until the next apply.

Both are thin callers of one reusable workflow, `destroy-environment.yml`, which holds
every step and guard and takes the target (`dev` or `prod`). Change the teardown there;
the callers keep only the trigger, the confirmation input and the concurrency group
(`terraform-<env>`, shared with Apply infrastructure). In both environments nothing is
deleted, buckets emptied included, until the data check, the in-cluster load balancer
check and the deletes-only plan have passed.

### Destroying everything

1. **Destroy dev infrastructure** from `dev`, then **Destroy prod infrastructure** from `main`.
2. Make sure the EC2 role has the bootstrap policy attached.
3. **Destroy shared infrastructure** from `main`. It runs `foundation.sh destroy` as the
   EC2 instance profile, the reverse of the build:
   - **Global DNS** first. Its marker is removed before anything is deleted. The hosted
     zone is kept by default so the registrar nameservers keep working: a zone Terraform
     created is removed from the state, an adopted zone was never in it. The next build
     finds the zone (public delegation, or the only zone with that name) and adopts it
     with the same logic it uses for any existing zone. Nothing to copy by hand.
   - With `destroy_dns_zone=true` a zone Terraform created is deleted (`prevent_destroy`
     is lifted for that run only; Route 53 refuses while it has records other than NS/SOA).
     An adopted zone is never deleted.
   - **Bootstrap** last. Its marker is removed first; then it detaches
     `axoview-runner-discovery`, empties the buckets and ECR, and destroys. The GitHub
     OIDC provider is deleted only if bootstrap created it.

Destroy reads bucket, table and role names from the Terraform state, so an apply that
failed halfway can still be destroyed; resources that were never created are skipped.
A destroy that stops partway resumes when re-run.

Always kept: your `TF_CONFIG_S3_URI` bucket (tfvars, applied records, the foundation's
empty state files), the hosted zone unless `destroy_dns_zone`, the EC2 runner and its role.
Rebuild with **Apply infrastructure** (target `dev`, from `dev`): the foundation is built
again first, automatically, because its markers are gone.
