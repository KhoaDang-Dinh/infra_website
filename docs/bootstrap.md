# Bootstrap

The bootstrap stack is the only Terraform layer that starts from local state.

It creates the shared primitives that all later automation depends on:

- GitHub Actions OIDC trust;
- immutable Axoview artifact S3/ECR storage;
- the versioned Terraform state bucket;
- a branch-scoped dev Terraform role;
- a branch-scoped production/global Terraform role.

After the first trusted administrative `terraform apply`, record these outputs as GitHub repository variables:

```text
AWS_REGION
AWS_ARTIFACT_PUBLISHER_ROLE_ARN
AWS_TERRAFORM_DEV_ROLE_ARN
AWS_TERRAFORM_PROD_ROLE_ARN
AXOVIEW_ARTIFACT_BUCKET
AXOVIEW_ECR_REPOSITORY
TF_STATE_BUCKET
```

The dev role is trusted only for `refs/heads/dev`. The production role is trusted only for `refs/heads/main`. This is intentional: production infrastructure should be changed only through promotion to `main`.

Remote state uses the S3 backend with `use_lockfile=true`; DynamoDB state locking is not used.
