# Deployment runbook

## 1. Bootstrap AWS trust and shared artifact storage

Run once from a trusted AWS administrative shell:

```bash
cd bootstrap/artifacts
cp terraform.tfvars.example terraform.tfvars
terraform init
terraform plan
terraform apply
```

If `token.actions.githubusercontent.com` already exists as an IAM OIDC provider in the account, set `github_oidc_provider_arn` instead of creating another provider.

After apply, add these GitHub repository variables:

```text
AWS_REGION
AWS_ARTIFACT_PUBLISHER_ROLE_ARN
AWS_TERRAFORM_DEV_ROLE_ARN
AWS_TERRAFORM_PROD_ROLE_ARN
AXOVIEW_ARTIFACT_BUCKET
AXOVIEW_ECR_REPOSITORY
TF_STATE_BUCKET
ROOT_DOMAIN
DEV_ALLOWED_IPV4_CIDRS_JSON
```

Example:

```text
AWS_REGION=ap-southeast-1
ROOT_DOMAIN=example.com
DEV_ALLOWED_IPV4_CIDRS_JSON=["203.0.113.10/32"]
```

Use your actual public egress IP/CIDR for the dev allowlist.

## 2. Create authoritative DNS

From the `main` branch, run **Apply infrastructure** with target `global`.

Read the `name_servers` Terraform output and configure those four nameservers at the external registrar. The registrar remains the registrar; Route 53 becomes authoritative DNS.

If a hosted zone already exists, import it into the global Terraform state rather than creating a second zone.

## 3. Create dev

Merge the full-system infrastructure into `dev`.

From `dev`, run **Apply infrastructure** with target `dev`.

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

## 4. Publish Axoview

Run **Publish Axoview artifacts** from the infra `dev` branch.

Until `Dockerfile.backend` is merged into Axoview `dev`, select the Axoview branch that contains that Dockerfile. After merge, publish Axoview `dev`.

Record the full 40-character Axoview Git SHA from the workflow summary.

## 5. Deploy dev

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

## 6. Promote to production

After dev is accepted, merge the same infrastructure into `main`.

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

## 7. Smoke checks

```text
https://dev.<domain>/
https://dev.<domain>/app
https://dev.<domain>/api/config

https://<domain>/
https://<domain>/app
https://<domain>/api/config
```

The dev URLs are reachable only from the configured WAF allowlist.

## 8. Current security boundary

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
