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
