# Axoview artifact pipeline

The first infrastructure milestone is intentionally smaller than a full website deployment. It proves that GitHub can produce immutable Axoview application artifacts and publish them to AWS without long-lived AWS credentials.

## Architecture

```text
KhoaDang-Dinh/axoview
        |
        | selected git ref
        v
KhoaDang-Dinh/infra_website GitHub Actions
        |
        | GitHub OIDC
        v
AWS IAM role
   |             |
   v             v
private S3      private ECR
frontend        backend image
release         <git-sha>
<git-sha>/
```

Artifacts are environment-neutral. Dev and production should deploy the exact same release identified by the Axoview Git SHA.

## AWS resources

`bootstrap/artifacts` creates:

- one private, versioned S3 artifact bucket;
- S3 Block Public Access on all four bucket settings;
- SSE-S3 encryption, avoiding a customer-managed KMS key charge for this artifact store;
- one private ECR repository with immutable tags and scan-on-push;
- the GitHub Actions OIDC provider, unless an existing provider ARN is supplied;
- one least-privilege IAM role that can publish release objects and push the backend repository.

AWS recommends limiting GitHub OIDC role trust with the `token.actions.githubusercontent.com:sub` condition. This stack allows only the `dev` and `main` branches of `KhoaDang-Dinh/infra_website`.

## Bootstrap once

This stack cannot use its own GitHub role until the role exists. Run the initial Terraform apply from a trusted administrative AWS session:

```bash
cd bootstrap/artifacts
cp terraform.tfvars.example terraform.tfvars
terraform init
terraform plan
terraform apply
```

If the AWS account already has the GitHub OIDC provider `token.actions.githubusercontent.com`, set `github_oidc_provider_arn` in `terraform.tfvars` rather than creating a duplicate.

After apply, copy the outputs into GitHub repository variables on `KhoaDang-Dinh/infra_website`:

```text
AWS_REGION                         = <aws_region>
AWS_ARTIFACT_PUBLISHER_ROLE_ARN    = <github_artifact_publisher_role_arn>
AXOVIEW_ARTIFACT_BUCKET            = <artifact_bucket_name>
AXOVIEW_ECR_REPOSITORY             = <ecr_repository_name>
```

No AWS access key or secret access key should be stored in GitHub.

## Publish a release

Run the **Publish Axoview artifacts** workflow from the `dev` branch and choose an Axoview ref.

The workflow resolves that ref to an immutable commit SHA and publishes:

```text
s3://<artifact-bucket>/releases/<git-sha>/frontend/
s3://<artifact-bucket>/releases/<git-sha>/release-manifest.json

<account>.dkr.ecr.<region>.amazonaws.com/axoview-backend:<git-sha>
```

ECR tags are immutable. If the SHA already exists, the workflow reuses it rather than attempting to overwrite it.

The release manifest records the frontend URI, ECR image URI, and image digest. **Deploy Axoview release** consumes it rather than rebuilding Axoview: it pins the digest in `deploy/k8s/overlays/<env>` for Argo CD ([gitops.md](gitops.md)).

Publishing is started by hand: **Publish AWS release** in the Axoview repository dispatches this workflow for the commit it runs on (Axoview `dev` -> infra `dev`, `master` -> `main`).

## Current Axoview branch note

The backend-only Dockerfile currently exists on the Axoview service branch until its application PR is merged. For the first pipeline test, select that branch as `app_ref`. After it merges to Axoview `dev`, use `dev`.

## Next infrastructure milestone

After this pipeline succeeds:

1. dev S3 website origin + CloudFront;
2. `dev.<domain>` Route 53 + ACM;
3. dev EKS/ALB consuming the ECR image digest;
4. verify `https://dev.<domain>/`, `/app`, and `/api/config`;
5. then add Cognito and the tenant-aware data layer;
6. promote the same release manifest to production.
