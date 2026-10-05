# infra_website

Infrastructure repository for the Axoview website/service.

## Repository boundary

Application source lives in `KhoaDang-Dinh/axoview`.

This repository owns AWS infrastructure and deployment configuration, including:

- GitHub OIDC deployment roles
- S3 frontend hosting
- ECR backend images
- CloudFront
- Route 53 and ACM
- EKS/ALB
- Cognito
- DynamoDB/S3 application data resources
- IAM / EKS Pod Identity
- OpenTelemetry / LGTM infrastructure

## Environments

```text
dev branch   -> dev.mydomain.com
main branch  -> mydomain.com
```

Dev and production must use separate data stores and Cognito resources. Production promotion should reuse the same immutable application artifacts already verified in dev.
