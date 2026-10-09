# Kubernetes runtime

The ALB created by Terraform targets the managed node group's instances on NodePort `30080`. Kubernetes routes that NodePort to the `axoview-api` Service and two or more API pods.

The template deliberately keeps:

```text
ENABLE_SERVER_STORAGE=false
AUTH_MODE=none
```

until the Axoview application implements the Cognito/JWT and tenant-aware S3/DynamoDB adapters. Infrastructure resources for Cognito, S3, DynamoDB, and EKS Pod Identity are provisioned ahead of that application change, but are not treated as active authorization or persistence merely because they exist.

The deployment workflow fills runtime placeholders from Terraform outputs and the promoted immutable release SHA.
