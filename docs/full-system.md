# Full Axoview AWS platform

## Environment model

```text
DEV   -> dev.<domain>
PROD  -> <domain>
```

Dev and prod are isolated at the infrastructure and data layers. They do not share Cognito users, application S3 data, DynamoDB tables, EKS clusters, or frontend deployment buckets.

## Request path

```text
Browser
  |
  v
Route 53
  |
  v
CloudFront + ACM
  |                    \
  | static              \ /api/*
  v                      v
private S3            ALB + ACM
frontend                 |
                         v
                      EKS Service
                      /        \
                  API pod     API pod
                      |
                EKS Pod Identity
                      |
               +------+------+
               |             |
               v             v
            DynamoDB         S3
            metadata      diagrams
```

The frontend calls relative `/api/*`, keeping one public origin per environment and avoiding normal frontend/backend CORS.

## Release flow

Application artifacts are built once from an Axoview Git SHA:

```text
Axoview SHA
   |
   +--> artifact S3/release/<sha>/frontend
   +--> ECR axoview-backend:<sha> + image digest
                    |
                    v
                 DEV deploy
                    |
                 verify
                    |
                    v
                 PROD deploy
```

Production must consume the same immutable SHA/digest tested in dev.

## Terraform layout

- `envs/bootstrap/state`, `envs/bootstrap/artifacts`: state bucket; cross-environment artifact S3, ECR, GitHub OIDC roles.
- `envs/global/dns`: the Route 53 hosted zone.
- `envs/dev`, `envs/prod`: one root (and state) per environment. Only settings differ: dev runs one NAT gateway and Spot nodes at `dev.<domain>`; prod a NAT per AZ at the apex `<domain>`.
- `modules/environment`: what both call. It composes one environment from the functional modules: `network`, `cluster` (EKS), `data` (S3, DynamoDB, app Pod Identity), `edge` (ALB, CloudFront, WAF, ACM, Route 53), `gitops`, `identity` (Cognito), `ai`, `observability`, `cost`.
- `deploy/k8s`: Axoview workload, synced by Argo CD.

The ALB and CloudFront live in one root: the module graph orders them (the ALB origin exists before CloudFront uses its DNS name), so no second apply is needed.

## Network model

Two AZs are used per environment.

```text
public subnets:
  ALB / NAT

private subnets:
  EKS worker nodes / Axoview pods

gateway endpoints:
  S3
  DynamoDB
```

Dev uses a single NAT gateway. Production uses one NAT gateway per AZ to avoid making one AZ's NAT a production egress dependency.

## Authentication

Each environment has its own Cognito User Pool and SPA client.

The infrastructure configures authorization-code OAuth and no client secret. The Axoview application still needs its planned Authorization Code + PKCE frontend integration and JWT verification in the API before Cognito can be considered complete end-to-end.

## Application data

Each environment receives:

- a private versioned S3 diagram-data bucket;
- a DynamoDB table with `PK` and `SK`;
- a dedicated EKS Pod Identity role limited to that bucket/table.

The intended application storage model remains immutable/versioned S3 diagram bodies plus DynamoDB metadata and optimistic concurrency.

The current Kubernetes workload keeps:

```text
ENABLE_SERVER_STORAGE=false
```

until that tenant-aware application adapter lands.

## Kubernetes add-ons required

Before applying the Axoview Ingress/HPA:

- AWS Load Balancer Controller
- Metrics Server
- ExternalDNS if Route 53 origin records are to be automated
- EKS Pod Identity Agent (the platform module enables the EKS add-on)

The full add-on IAM/Helm installation should be managed in this infrastructure repository, not in the Axoview application repository.

## Observability target

The platform target is:

```text
Axoview pods
   |
  OTLP
   v
OpenTelemetry Collector
   |
   +--> Loki
   +--> Mimir/Prometheus
   +--> Tempo
             |
             v
           Grafana
```

Infrastructure-level metrics/logs can be collected before Axoview application tracing is added. Application tracing belongs in the Axoview repository.

## Apply order

For each environment:

1. bootstrap shared artifacts/OIDC once;
2. apply `platform`;
3. install EKS add-ons;
4. deploy Axoview API and ALB ingress;
5. verify the API origin and TLS;
6. apply `edge`;
7. copy the selected frontend artifact into the environment frontend bucket;
8. verify `/`, `/app`, and `/api/config`;
9. enable Cognito in Axoview after the application auth code lands.

## Production rule

No feature branch deploys directly to production. Application work reaches dev first, is tested there, then the exact immutable release is promoted to prod.
