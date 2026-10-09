# infra_website

AWS infrastructure and deployment repository for Axoview.

Application source lives in `KhoaDang-Dinh/axoview`. This repository owns cloud infrastructure, deployment, environment separation, and release promotion.

## Architecture

```text
                         Route 53
                            |
                  +---------+---------+
                  |                   |
          dev.<domain>              <domain>
              DEV                    PROD
                  |                   |
              CloudFront          CloudFront
             + WAF allowlist          |
              /      \              /      \
             /        \            /        \
     private S3      /api/*   private S3    /api/*
       frontend        |        frontend       |
                       v                       v
                  public ALB              public ALB
             CloudFront-only SG      CloudFront-only SG
                       |                       |
                  NodePort 30080          NodePort 30080
                       |                       |
                  private EKS              private EKS
                  Spot nodes            On-Demand nodes
                       |                       |
              +--------+--------+      +-------+--------+
              |                 |      |                |
          DynamoDB           S3 data DynamoDB         S3 data
          Cognito            Pod ID  Cognito          Pod ID
```

CloudFront is the only public application entry point. The ALB accepts HTTPS only from the AWS-managed CloudFront origin-facing prefix list. The browser uses same-origin `/api/*`; no backend URL is compiled into the frontend.

## Environment model

```text
infra_website/dev   -> dev.<domain>
infra_website/main  -> <domain>
```

Dev is IP-restricted at CloudFront with WAF. Prod is public at the edge and will use Cognito customer authentication when the Axoview application integration lands.

Dev and prod have separate VPCs, EKS clusters, frontend buckets, data buckets, DynamoDB tables, Cognito pools/clients, ALBs, CloudFront distributions, and Terraform state.

## Immutable release model

```text
Axoview Git SHA
   |
   +-> S3: releases/<sha>/frontend/
   +-> ECR: axoview-backend:<sha>
   +-> release-manifest.json
```

A release is built once. Dev deploys that exact SHA. Only after the dev smoke test succeeds is a dev promotion marker written. Production refuses to deploy a SHA without that marker.

## Repository layout

```text
bootstrap/artifacts/   one-time OIDC, state bucket, artifact bucket, ECR, deploy roles
global/dns/            Route 53 hosted zone
modules/environment/   reusable complete environment
envs/dev/              dev stack
envs/prod/             prod stack
k8s/                   Axoview runtime template
.github/workflows/     validate, publish, apply, promote
docs/                  operating documentation
```

## First deployment

1. Apply `bootstrap/artifacts` from a trusted local AWS administrator session.
2. Add the bootstrap outputs as GitHub repository variables.
3. Apply `global/dns` from `main`.
4. At the registrar, replace the domain nameservers with the four Route 53 nameservers.
5. Merge infrastructure to `dev` and apply the dev stack.
6. Publish an Axoview Git SHA.
7. Deploy that SHA to dev and verify the smoke test.
8. Promote infrastructure to `main`.
9. Deploy the same SHA to prod.

See [docs/runbook.md](docs/runbook.md).

## Current application boundary

Infrastructure provisions Cognito, S3, DynamoDB, and Pod Identity now, but the current Axoview backend does not yet implement trusted Cognito JWT identity or tenant-aware AWS storage.

Until those application changes land, Kubernetes deliberately runs:

```text
AUTH_MODE=none
ENABLE_SERVER_STORAGE=false
```

Do not turn on server-side multi-user persistence merely because the AWS data resources exist.
