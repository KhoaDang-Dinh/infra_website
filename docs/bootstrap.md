# Bootstrap

The bootstrap stack is the only Terraform layer that does not keep its state in the
bucket it creates. **Apply infrastructure** stores it in your own bucket instead, under
`<TF_CONFIG_S3_URI>/bootstrap/` (see below). Run by hand from a trusted shell, it still
uses local state.

## Where bootstrap runs

Run bootstrap on the trusted **self-hosted EC2 GitHub runner** (or directly in a shell on that EC2 instance). The EC2 instance must already have an instance profile strong enough to create the bootstrap AWS resources.

The instance profile is the bootstrap identity only. Normal infrastructure and application changes use GitHub OIDC roles after discovery.

## Human-owned GitHub variables

Human/operator configuration lives in GitHub repository variables, not in the generated SSM contract:

```text
AWS_REGION=ap-southeast-1
ROOT_DOMAIN=example.com
DEV_ALLOWED_IPV4_CIDRS_JSON=["203.0.113.10/32"]
```

Important:

- `AWS_REGION` is the AWS deployment region.
- `ROOT_DOMAIN` is the DNS domain that Route 53 will manage.
- `DEV_ALLOWED_IPV4_CIDRS_JSON` contains the public egress CIDR(s) of the **user/browser that needs to open the dev site**.
- `ACCESS_CONTROL_MODE` (optional, dev only): `ON` (default) enforces that allowlist with a CloudFront WAF; `OFF` keeps the WAF attached but allows everyone, so dev is public and the allowlist is not required.
- Do **not** substitute the EC2 runner's public IP unless the runner itself is intentionally the dev viewer.

### Terraform inputs and what is saved in S3

The operator inputs are `root_domain` (every stack) and, for dev, `access_control_mode` (default `ON`)
and `dev_allowed_ipv4_cidrs` (required while the mode is `ON`).
They come from the GitHub variables `ROOT_DOMAIN`, `ACCESS_CONTROL_MODE` and `DEV_ALLOWED_IPV4_CIDRS_JSON`;
no file has to exist. With `TF_CONFIG_S3_URI=s3://my-config-bucket/axoview` the
workflows also use that bucket:

| Object | Written by | Read by |
|---|---|---|
| `axoview/<target>.tfvars` | you, **optional** | Apply and Destroy; overrides the GitHub variables for anything it sets |
| `axoview/applied/<target>.tfvars.json` | Apply, after every successful apply (the exact inputs, from the plan) | Destroy, when there is no `<target>.tfvars` |
| `axoview/bootstrap/…` | Apply (bootstrap state and completion marker) | Apply |

- Order of precedence: `<target>.tfvars`, then (destroy only) `applied/<target>.tfvars.json`,
  then GitHub variables. A run fails early, naming the variable, only when a required
  input has no source at all.
- `<target>.tfvars` may not set `aws_region`, `artifact_bucket_name`, `ecr_repository_name`,
  `deployment_role_arn` or `release_sha`; those come from SSM, and the run fails if it tries.
  The same keys are dropped when a destroy reads the applied record.
- Templates for the optional files sit next to their stacks: `envs/dev/terraform.tfvars.example`, `envs/prod/terraform.tfvars.example`, `envs/global/dns/terraform.tfvars.example`.
- Access: the Terraform roles have `PowerUserAccess`, so a bucket in the **same account**
  works with no extra policy. A bucket in another account needs a bucket policy granting
  `s3:GetObject` and `s3:PutObject` to both `axoview-github-terraform-*` roles. Turn on bucket
  versioning so earlier applied records and bootstrap state can be recovered.

### Bootstrap state and completion marker

With `TF_CONFIG_S3_URI=s3://my-config-bucket/axoview`, bootstrap uses:

```text
s3://my-config-bucket/axoview/bootstrap/artifacts/terraform.tfstate   Terraform state (S3 backend, lock file)
s3://my-config-bucket/axoview/bootstrap/complete.json                 written only after a successful bootstrap
```

**Apply infrastructure** skips bootstrap only when `complete.json` exists, the SSM
contract exists, and every GitHub role it names exists. Otherwise it runs bootstrap
again. Because the state is in your bucket from the first resource onwards, a failed
bootstrap resumes where it stopped instead of leaving untracked buckets and roles.

- `TF_CONFIG_S3_URI` is **required** whenever bootstrap has to run.
- State written by older versions under `axoview-terraform-state-<account>-<region>/bootstrap/`
  is copied to the new location automatically the first time.
- The EC2 role needs, during bootstrap: `s3:GetObject`, `s3:PutObject` and `s3:DeleteObject`
  on `my-config-bucket/axoview/bootstrap/*`, plus `s3:ListBucket` and `s3:GetBucketLocation`
  on `my-config-bucket`.
- After bootstrap, the `axoview-runner-discovery` policy includes read access to
  `complete.json` and `s3:ListBucket` on the bucket, so the check keeps working
  once the strong bootstrap policy is detached.
- `complete.json` records a hash of `envs/bootstrap/artifacts/*.tf`. When that code changes
  (for example a trust policy), the next **Apply infrastructure from `dev`** re-applies
  bootstrap automatically, so the EC2 role needs the bootstrap policy again at that point.
  Runs from `main` never re-apply it: they warn when `main` differs from what dev applied,
  and only the very first bootstrap may start there. See runbook step 4.
- To force a full re-bootstrap, delete `complete.json`. Never delete the state file
  while the resources it tracks still exist.

### GitHub OIDC subject formats

GitHub sends the OIDC `sub` claim in one of two forms:

```text
repo:KhoaDang-Dinh/infra_website:ref:refs/heads/dev
repo:KhoaDang-Dinh@43160084/infra_website@1405449819:ref:refs/heads/dev   (with immutable owner/repo IDs)
```

Every role trusts both. The IDs are the `github_owner_id`, `github_repository_id` and
`github_application_repository_id` bootstrap variables; check them with
`gh api repos/<owner>/<repo> --jq '.owner.id, .id'`. They never change, even if a
repository is renamed or transferred.

## What bootstrap creates

The stack creates:

- GitHub Actions OIDC trust;
- immutable Axoview artifact S3/ECR storage;
- the versioned Terraform state bucket;
- branch-scoped dev and production Terraform roles: `PowerUserAccess` plus IAM on their
  own environment's roles only (`axoview-dev-*` or `axoview-prod-*`; never
  `axoview-github-*`);
- dev and production deployment roles;
- a read-only runner-discovery IAM policy;
- a generated SSM bootstrap contract.

Generated values are published under:

```text
/axoview/bootstrap/aws_region
/axoview/bootstrap/terraform_state_bucket
/axoview/bootstrap/artifact_bucket
/axoview/bootstrap/ecr_repository
/axoview/bootstrap/terraform_dev_role_arn
/axoview/bootstrap/terraform_prod_role_arn
/axoview/bootstrap/deployer_dev_role_arn
/axoview/bootstrap/deployer_prod_role_arn
```

Bucket names and role ARNs therefore do not need to be copied into GitHub variables.

## Identity handoff

```text
EC2 instance profile
  -> foundation: bootstrap + global DNS (build and teardown) + SSM discovery
  -> deleting the axoview-<env>-* IAM roles during an environment destroy

GitHub Actions OIDC
  -> terraform-dev / terraform-prod (envs/dev, envs/prod only)
  -> deployer-dev / deployer-prod
```

The self-hosted runner must be online before running the AWS workflows.

Remote state uses the S3 backend with `use_lockfile=true`; DynamoDB state locking is not used.

Bootstrap is layer 1 of the shared foundation; global DNS (`envs/global/dns`) is layer 2 and is
built and torn down the same way, by the same identity. `.github/scripts/terraform/foundation.sh`
runs `apply` in **Apply infrastructure** (bootstrap, then global DNS) and `destroy` in
**Destroy shared infrastructure** (global DNS, then bootstrap), with the same state
locations, backends and inputs. See runbook sections 2 and 10.
