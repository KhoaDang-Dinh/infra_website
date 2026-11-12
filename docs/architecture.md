# Full-system architecture

## Request path

```text
Browser
  |
  | HTTPS
  v
CloudFront
  |-----------------------------|
  |                             |
  | static                      | /api/*
  v                             v
private S3                    ALB :443
                                |
                                | HTTP :3001 to pod IPs, least
                                | outstanding requests (target group
                                v  filled by TargetGroupBinding)
                         API pod   API pod  ...
                            \       /
                             +-----+
                               |
                     EKS Pod Identity
                         /          \
                        v            v
                 DynamoDB          S3 data
```

The ALB has no general-internet ingress rule. Its security group permits port 443 only from the AWS-managed CloudFront origin-facing prefix list.

## Network

Each environment gets a separate VPC and two Availability Zones.

```text
public subnet A   public subnet B
      |                 |
      +------ ALB ------+
      |
      +-- NAT gateway (single NAT baseline)

private subnet A  private subnet B
      |                 |
      +---- EKS nodes --+
```

S3 and DynamoDB gateway endpoints are included so those data paths do not require NAT.

Dev uses Spot worker capacity as the cost-optimized baseline. Prod uses On-Demand workers and ALB deletion protection.

## Identity

There are three separate identity planes:

1. **GitHub -> AWS**: GitHub OIDC with branch-scoped IAM roles. No long-lived AWS access keys.
2. **EKS pod -> AWS**: EKS Pod Identity. The Axoview service account receives only the application data role. Besides its data, that role may run `cognito-idp:ListUsers` on its own environment's user pool (`modules/identity/app_user_lookup.tf`), so the API can find an account by verified email when a diagram is shared.
3. **Customer -> application**: separate Cognito pool/client per environment, Authorization Code flow with no client secret. Application JWT verification is still an Axoview code task.

## Data

Each environment has:

- private versioned S3 frontend bucket;
- private versioned S3 application-data bucket;
- DynamoDB PAY_PER_REQUEST metadata table with PITR;
- separate Cognito user pool and SPA client.

The intended application model is S3 for immutable/versioned diagram bodies and DynamoDB for ownership, metadata, folder/share state, and optimistic concurrency.

## Observability

The EKS `amazon-cloudwatch-observability` add-on is installed using Pod Identity, enabling the AWS baseline for Container Insights/Application Signals. Axoview should later add OpenTelemetry SDK instrumentation and can export standard OTLP to an LGTM collector without changing the environment boundary.

## Release lifecycle

```text
Axoview source
    |
    v
Push images to ECR (manual, axoview)
    |
    +---- axoview-backend:<branch>-<sha>   (immutable)
    +---- axoview-frontend:<branch>-<sha>  (immutable)
    |
    v
Argo CD Image Updater (dev cluster) sets the tags on the dev Application
    |
    v
Argo CD dev sync -> API rollout -> in-cluster smoke test -> frontend to S3 + CloudFront
    |
    v
Promote dev to prod PR (master-<sha> only) -> merge
    |
    v
Argo CD prod sync (same images, same order)
```
