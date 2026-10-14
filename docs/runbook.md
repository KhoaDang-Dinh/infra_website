# Deployment runbook

## 0. Required self-hosted EC2 runner

AWS workflows in this project are intended to run on the trusted self-hosted EC2 GitHub runner.

Before deployment:

1. register the EC2 instance as a GitHub self-hosted runner;
2. attach the bootstrap-capable EC2 instance profile;
3. install the AWS CLI, Terraform, Docker, jq, git, Node.js, and kubectl as required by the workflows;
4. make sure the runner is online in GitHub Actions.

The EC2 instance profile performs bootstrap and reads SSM discovery data. Normal infrastructure/application mutations then switch to GitHub OIDC roles.

## 1. Configure operator inputs

Set these GitHub repository variables:

```text
AWS_REGION=ap-southeast-1
ROOT_DOMAIN=example.com
DEV_ALLOWED_IPV4_CIDRS_JSON=["203.0.113.10/32"]
```

`DEV_ALLOWED_IPV4_CIDRS_JSON` is the user's/browser's public egress CIDR. It is not the self-hosted runner IP unless that runner is intentionally the browser/client.

Also set `TF_CONFIG_S3_URI` to a bucket you own (e.g. `s3://my-config-bucket/axoview`). Bootstrap keeps its
Terraform state and completion marker there, and the bucket can also hold your tfvars files; see
[bootstrap.md](bootstrap.md#bootstrap-state-and-completion-marker).

## 2. Bootstrap AWS trust and shared artifact storage

On the self-hosted EC2 runner:

```bash
cd bootstrap/artifacts
cp terraform.tfvars.example terraform.tfvars
# set aws_region only
terraform init
terraform plan
terraform apply
```

If `token.actions.githubusercontent.com` already exists as an IAM OIDC provider in the account, set `github_oidc_provider_arn` instead of creating another provider.

Bootstrap publishes generated identifiers and role ARNs under `/axoview/bootstrap/*` in SSM. Do not manually copy those generated values into GitHub variables.

## 3. Create authoritative DNS

From the `main` branch, run **Apply infrastructure** with target `global`. It
publishes the zone ID to SSM (`/axoview/global/route53_zone_id`); the dev and prod
stacks look the zone up by that ID, never by name.

- **The domain already has a public hosted zone:** it is adopted, not duplicated.
  Terraform only references it and never deletes it. When several zones share the
  name, the one the domain is delegated to (checked against public DNS) wins, or the
  one named by the optional GitHub variable `ROUTE53_ZONE_ID`.
- **An earlier run created a duplicate:** it is deleted only if Terraform created it,
  it still holds only NS/SOA records, and public DNS (or `ROUTE53_ZONE_ID`) confirms
  the other zone is the delegated one. Otherwise the run stops and asks for `ROUTE53_ZONE_ID`.
- **No zone yet:** Terraform creates one (with `prevent_destroy`). Read the
  `name_servers` output and set those four nameservers at the registrar.

## 4. Create dev

Merge the full-system infrastructure into `dev`.

From `dev`, run **Apply infrastructure** with target `dev`.

`dev` is the early stage for **every** infrastructure change, including bootstrap
(GitHub OIDC trust, the Terraform and deployer roles, the artifact bucket and ECR).
Bootstrap is shared by dev and prod, so:

1. Merge the change into `dev`.
2. Run **Apply infrastructure** (target `dev`) from `dev`. If `bootstrap/artifacts`
   changed, this run re-applies bootstrap first (the EC2 role needs the bootstrap
   policy for that run), then the dev stack.
3. Check the run: **Show OIDC claims and role trust** must say `sub matches the
   trust policy`, and the dev site must pass its smoke checks.
4. Only then promote `dev` to `main` (step 7).

Runs from `main` never re-apply bootstrap code. When `main` differs from what `dev`
applied they print a warning and keep the deployed roles; when bootstrap is broken
they stop and ask for a repair from `dev`. Only the very first bootstrap may start from `main`.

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

## 5. Publish Axoview

Run **Publish Axoview artifacts** from the infra `dev` branch.

Until `Dockerfile.backend` is merged into Axoview `dev`, select the Axoview branch that contains that Dockerfile. After merge, publish Axoview `dev`.

Record the full 40-character Axoview Git SHA from the workflow summary.

## 6. Deploy dev

Run **Deploy Axoview release** from infra `dev`:

```text
environment=dev
release_sha=<full Axoview SHA>
```

The workflow reads the dev deployment contract from SSM (it runs no Terraform, so
it needs no tfvars) and:

- verifies the release manifest, frontend artifact and ECR image;
- copies the static build into the dev frontend bucket and invalidates CloudFront;
- deploys the matching ECR image to EKS and waits for rollout;
- smoke-tests the backend inside the cluster (`kubectl port-forward`; the ALB only accepts CloudFront), and the public site for prod. Dev is WAF-restricted, so for dev it checks the published files and that CloudFront is `Deployed`;
- writes `releases/<sha>/promotions/dev.json` in the artifact bucket only after all of that succeeds.

## 7. Promote to production

After dev is accepted, merge the same infrastructure into `main`. Promote the whole
of `dev`, not single files: the `main` workflows, the bootstrap code and the trust
policies must match what dev ran, or prod runs repeat problems dev already fixed.

Before the first prod run, check from `main` that the prod roles accept `main`:
**Apply infrastructure** (target `prod`) runs **Show OIDC claims and role trust**
before logging in; it must say `sub matches the trust policy`.

Run **Apply infrastructure** from `main` with:

```text
target=prod
confirm_prod=PROD
```

Then run **Deploy Axoview release** from `main` with the exact SHA that passed dev:

```text
environment=prod
release_sha=<same SHA>
```

The CD gate refuses a prod release without `releases/<sha>/promotions/dev.json`, and
the job waits on the GitHub `prod` environment's protection rules (add required
reviewers there).

### Which Terraform config each run loads

| Run | Branch | Stack | Inputs (under `TF_CONFIG_S3_URI`) |
|---|---|---|---|
| Apply infrastructure, target `global` | `main` | `global/dns` | `global.tfvars` if present, else GitHub variables; saves `applied/global.tfvars.json` |
| Apply infrastructure, target `dev` | `dev` | `envs/dev` | `dev.tfvars` if present, else GitHub variables; saves `applied/dev.tfvars.json` |
| Apply infrastructure, target `prod` | `main` | `envs/prod` | `prod.tfvars` if present, else GitHub variables; saves `applied/prod.tfvars.json` |
| Destroy dev infrastructure | `dev` | `envs/dev` | `dev.tfvars`, else `applied/dev.tfvars.json`, else GitHub variables |
| Destroy prod infrastructure | `main` | `envs/prod` | `prod.tfvars`, else `applied/prod.tfvars.json`, else GitHub variables |
| Deploy Axoview release / Deploy website | `dev` or `main` | none | none (SSM contract only) |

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

Teardown has two levels: an environment, or everything the environments share.
All destroy workflows run on the self-hosted runner and plan with the inputs the
last apply used (`<target>.tfvars` if you keep one, else `applied/<target>.tfvars.json`,
else GitHub variables).

| | Dev | Prod | Shared |
|---|---|---|---|
| Workflow | **Destroy dev infrastructure** | **Destroy prod infrastructure** | **Destroy shared infrastructure** |
| Deletes | `envs/dev` | `envs/prod` | bootstrap (OIDC roles, runner-discovery policy, state bucket, artifact bucket, ECR, SSM contract); the Route 53 zone only with `destroy_dns_zone` |
| Run from | `dev` | `main` | `main` |
| Confirmation | `DESTROY DEV` | `DESTROY PROD` | `DESTROY SHARED` |
| Gate | `dev` environment rules | `prod` environment rules | `prod` environment rules |
| Refuses when | app data exists (unless `allow_data_destroy`) | same | dev or prod still has resources; releases exist (unless `allow_release_artifacts_destroy`) |
| Identity | dev Terraform role (OIDC), then the EC2 instance profile deletes the `axoview-dev-*` IAM roles | prod Terraform role (OIDC), then the EC2 instance profile deletes the `axoview-prod-*` IAM roles | zone: prod Terraform role; bootstrap: EC2 instance profile |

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

### Destroying everything

1. **Destroy dev infrastructure** from `dev`, then **Destroy prod infrastructure** from `main`.
2. Attach the bootstrap policy to the EC2 role. The shared destroy deletes the OIDC
   roles, so it runs as the instance profile, not over OIDC.
3. **Destroy shared infrastructure** from `main`.
   - With `destroy_dns_zone=false` (default) the hosted zone stays, so the registrar
     nameservers keep working. Its Terraform state is copied to
     `<TF_CONFIG_S3_URI>/bootstrap/preserved/global-dns.terraform.tfstate` before
     the state bucket is deleted. After the next bootstrap, copy it back to
     `s3://<new state bucket>/global/dns/terraform.tfstate` before applying `target=global`.
   - With `destroy_dns_zone=true` the zone is deleted; `prevent_destroy` is lifted
     for that run only. Route 53 refuses while the zone has records other than NS/SOA.
   - The GitHub OIDC provider is deleted only if bootstrap created it.

Destroy reads bucket and table names from the Terraform state, so an apply that
failed halfway can still be destroyed; resources that were never created are skipped.

Always kept: your `TF_CONFIG_S3_URI` bucket (tfvars, applied records, bootstrap state),
the EC2 runner and its role. Rebuild with **Apply infrastructure** (target `dev`, from `dev`):
bootstrap runs again automatically because the completion marker is removed.
