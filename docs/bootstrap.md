# Bootstrap

The bootstrap stack is the only Terraform layer that starts from local state.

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
- Do **not** substitute the EC2 runner's public IP unless the runner itself is intentionally the dev viewer.

### Optional: Terraform config files in your own S3 bucket

Instead of `ROOT_DOMAIN` and `DEV_ALLOWED_IPV4_CIDRS_JSON`, you can keep one
tfvars file per stack in an S3 bucket you own and point one variable at it:

```text
TF_CONFIG_S3_URI=s3://my-config-bucket/axoview
```

```bash
aws s3 cp config/global.tfvars.example s3://my-config-bucket/axoview/global.tfvars   # then edit
aws s3 cp config/dev.tfvars.example    s3://my-config-bucket/axoview/dev.tfvars
aws s3 cp config/prod.tfvars.example   s3://my-config-bucket/axoview/prod.tfvars
```

- **Apply infrastructure** and **Destroy dev infrastructure** download
  `<TF_CONFIG_S3_URI>/<target>.tfvars` after assuming the Terraform role and pass
  it to `terraform plan`. The file wins over the GitHub variables for anything it sets.
- Only `AWS_REGION` stays required in GitHub. A missing file fails the run.
- The file may not set `aws_region`, `artifact_bucket_name`, `ecr_repository_name`,
  `deployment_role_arn` or `release_sha`; those come from SSM, and the run fails if it tries.
- Access: the Terraform roles have `PowerUserAccess`, so a bucket in the **same account**
  works with no extra policy. A bucket in another account needs a bucket policy that
  grants `s3:GetObject` to both `axoview-github-terraform-*` roles. Turn on bucket
  versioning: the run summary records the S3 version and SHA-256 of the file it used.

## What bootstrap creates

The stack creates:

- GitHub Actions OIDC trust;
- immutable Axoview artifact S3/ECR storage;
- the versioned Terraform state bucket;
- branch-scoped dev and production Terraform roles;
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
  -> bootstrap + SSM discovery

GitHub Actions OIDC
  -> terraform-dev / terraform-prod
  -> deployer-dev / deployer-prod
```

The self-hosted runner must be online before running the AWS workflows.

Remote state uses the S3 backend with `use_lockfile=true`; DynamoDB state locking is not used.
