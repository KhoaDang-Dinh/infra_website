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

From the `main` branch, run **Apply infrastructure** with target `global`.

Read the `name_servers` Terraform output and configure those four nameservers at the external registrar. The registrar remains the registrar; Route 53 becomes authoritative DNS.

If a hosted zone already exists, import it into the global Terraform state rather than creating a second zone.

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
- private two-AZ EKS worker subnets;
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
target=dev
release_sha=<full Axoview SHA>
```

The workflow:

- verifies the release exists;
- records the SHA in Terraform state;
- copies the static build into the dev frontend bucket;
- invalidates CloudFront;
- deploys the matching ECR image to EKS;
- waits for rollout;
- smoke-tests `https://dev.<domain>/api/config`;
- writes `promotions/dev.json` only after success.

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
target=prod
release_sha=<same SHA>
confirm_prod=PROD
```

The prod workflow refuses a release without the successful dev marker.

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

Both destroy workflows run on the self-hosted runner, read the same
`<TF_CONFIG_S3_URI>/<env>.tfvars` that apply used, and refuse to delete
application data unless `allow_data_destroy=true`.

| | Dev | Prod |
|---|---|---|
| Workflow | **Destroy dev infrastructure** | **Destroy prod infrastructure** |
| Run from | `dev` | `main` |
| Confirmation | `DESTROY DEV` | `DESTROY PROD` |
| Extra gate | `dev` environment rules | `prod` environment rules (add required reviewers) |
| S3 config | optional | required (`TF_CONFIG_S3_URI` with `prod.tfvars`) |

The prod workflow switches off the ALB's deletion protection only after the
confirmation, data check and a deletes-only destroy plan have all passed. If the
destroy then fails partway, re-run it; the protection stays off until the next apply.

Always preserved: the Route 53 zone (`global/dns` has `prevent_destroy`; deleting it
would change the registrar nameservers), the Terraform state and artifact buckets,
ECR images, and the GitHub OIDC/IAM bootstrap. Rebuild with **Apply infrastructure**.
