# Kubernetes runtime

Superseded by `deploy/k8s` (synced by Argo CD). The ALB created by Terraform now targets the API pods directly (IP targets, least outstanding requests), registered by the AWS Load Balancer Controller's TargetGroupBinding; see `docs/gitops.md`.

The template deliberately keeps:

```text
ENABLE_SERVER_STORAGE=false
AUTH_MODE=none
```

until the Axoview application implements the Cognito/JWT and tenant-aware S3/DynamoDB adapters. Infrastructure resources for Cognito, S3, DynamoDB, and EKS Pod Identity are provisioned ahead of that application change, but are not treated as active authorization or persistence merely because they exist.

The deployment workflow fills runtime placeholders from Terraform outputs and the promoted immutable release SHA.
