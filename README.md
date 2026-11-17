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
              pod IPs, least busy     pod IPs, least busy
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

### EKS instance types

Dev and prod run `t3.medium` (x86_64) with the `AL2023_x86_64_STANDARD`
EKS AMI by default, because the Axoview images are amd64-only for now.

To switch an environment to Graviton (`t4g.medium`,
`AL2023_ARM_64_STANDARD`), set the GitHub repository variable
`DEV_NODE_ARCHITECTURE` or `PROD_NODE_ARCHITECTURE` to `arm64` (anything
else, or unset, means `x86_64`). It reaches Terraform as
`TF_VAR_node_architecture`; `node_architecture` in
`<TF_CONFIG_S3_URI>/<env>.tfvars` wins over it.

`node_instance_types` and `node_ami_type` in the tfvars file override what
the architecture picks. The cluster module refuses a plan whose instance
types and AMI type do not share one architecture.

Before switching an existing environment, verify that every deployed
Axoview image and Kubernetes workload supports the target architecture
(`linux/arm64` or `linux/amd64`). A switch replaces the EKS node groups
(`module.environment.module.cluster.aws_eks_node_group.this`, and
`zone_reserve` in prod), which the migration guard refuses by default. Run
**Apply infrastructure** with `migration_mode=plan-only` to review it, then
again with `allow_migrate` ticked: that lets the node groups (and nothing
else protected) be replaced. Expect downtime while the node groups are
replaced.

## Immutable release model

```text
Axoview (dev|master @ sha) --"Push images to ECR"--> ECR axoview-backend:<branch>-<sha>
                                                     ECR axoview-frontend:<branch>-<sha>
ECR --Argo CD Image Updater--> dev Application --Argo CD--> dev cluster
dev (master-<sha>, healthy) --"Promote dev to prod" PR--> deploy/k8s/overlays/prod (main)
deploy/k8s --"Publish deploy bundle"--> ECR axoview-deploy:<env> --Argo CD--> cluster
```

A release is built once, by hand, in the Axoview repository (**Push images to ECR**); the registry is the only contract between the two repositories. Dev picks new images up by itself; prod only gets a `master-<sha>` release dev is already running, through a pull request you merge. Each sync smoke-tests the API in the cluster before publishing the frontend ([docs/gitops.md](docs/gitops.md)).

## Repository layout

```text
envs/                  one Terraform root per stack, each with its own state
  bootstrap/state/       Terraform state bucket (applied once, by hand)
  bootstrap/artifacts/   OIDC, artifact bucket, ECR, deploy roles
  global/dns/            Route 53 hosted zone
  dev/  prod/            the environments: settings only, both call modules/environment
modules/               shared Terraform, one module per function
  environment/           composes one environment from the modules below
  network/               VPC, subnets, NAT, gateway endpoints
  cluster/               EKS, nodes, add-ons, Container Insights log groups
  data/                  frontend and data buckets, app table, API pod role
  edge/                  ALB, CloudFront, WAF, certificates, DNS, canary weight, traffic logs
  gitops/                Pod Identity roles of the in-cluster GitOps workloads
  identity/              Cognito, Google sign-in
  ai/                    Bedrock guardrail and grants, docs search vectors
  observability/         alarms, dashboard, metric filters, synthetic checks, canary abort
  cost/                  budgets, cost anomaly alerts
deploy/k8s/            Argo CD-synced workload: base/, overlays/<env>/ (release pin), argocd/ (Helm values)
.github/workflows/     validate, publish, apply, promote
.github/scripts/       the workflows' scripts, by function (terraform/, deploy/, release/, tools/)
docs/                  operating documentation
```

## First deployment

> **Runner requirement:** AWS bootstrap, infrastructure apply/destroy, and Axoview AWS deployment are designed to run on the trusted self-hosted EC2 GitHub runner. The EC2 instance profile is used only for bootstrap/SSM discovery; mutating workflow steps then assume GitHub OIDC roles.

Configure these GitHub repository variables before normal automation:

```text
AWS_REGION=ap-southeast-1
ROOT_DOMAIN=example.com
DEV_ALLOWED_IPV4_CIDRS_JSON=["203.0.113.10/32"]
```

`DEV_ALLOWED_IPV4_CIDRS_JSON` is the public egress CIDR of the **human/browser that must access dev**, not the EC2 runner IP.
Dev is served over IPv4 only, so the address to list is the one `https://checkip.amazonaws.com` shows.
Anyone else gets CloudFront's "Request blocked" page; if your ISP changes your IP, update the variable and run Apply infrastructure for dev again.

Optional `ACCESS_CONTROL_MODE` switches that allowlist: `ON` (default, also when unset) enforces it; `OFF` switches the WAF to allow everyone, so dev is public (IPv6 included), and `DEV_ALLOWED_IPV4_CIDRS_JSON` is then not required. A change takes effect on the next Apply infrastructure for dev; it only flips the WAF's default action, so the WAF is never deleted or recreated. Prod has no allowlist and ignores it.

1. Attach the bootstrap policy to the EC2 runner's instance profile.
2. From `dev`, run **Apply infrastructure** with target `dev`. Its first step builds the
   shared foundation as the EC2 instance profile: bootstrap (generated bucket names and
   GitHub OIDC role ARNs go to `/axoview/bootstrap/*` in SSM), then global DNS (Route 53
   zone, adopted if it exists). Set the printed nameservers at the registrar if the zone is new.
3. The same run then applies the dev environment with the dev OIDC role.
4. Teardown is the reverse: destroy the environments, then **Destroy shared infrastructure**
   (global DNS, then bootstrap, as the EC2 instance profile).
5. Axoview `dev` deploys the exact green SHA through its own AWS deployment workflow.
6. Verify the dev site from an IP included in `DEV_ALLOWED_IPV4_CIDRS_JSON`.

See [docs/runbook.md](docs/runbook.md). Mobile app sign-in and API: [docs/mobile-app.md](docs/mobile-app.md). How it survives one AZ failure, and the CloudWatch alarms: [docs/observability.md](docs/observability.md). What it costs to run, and the Infracost check on pull requests and applies: [docs/cost.md](docs/cost.md). How to ship a breaking infrastructure change without downtime (expand/contract, canary, blue/green), and the Apply infrastructure inputs for it (`migration_mode`, `allow_replace`, `api_canary_image`, `api_canary_weight`): [docs/breaking-changes.md](docs/breaking-changes.md).

## Application contract

Both environments run the API with accounts on (`ACCOUNTS`, set by `argocd-bootstrap.sh` into `axoview-runtime-config`):

```text
AUTH_MODE=cognito            sign-in with Cognito (email, plus Google when configured)
ENABLE_SERVER_STORAGE=true   per-user workspaces
STORAGE_ADAPTER=aws          diagrams in S3, metadata in DynamoDB (Pod Identity)
```

The API also serves `GET /api/sync/events`, the realtime multi-device sync stream (CloudFront route `/api/sync/*`, uncompressed), and drains on SIGTERM.

Set the repository variable `PROD_ACCOUNTS` (or `DEV_ACCOUNTS`) to `off` to run an environment without sign-in or server storage, for example before rolling back to an Axoview build older than `master-6987277`, which rejects `AUTH_MODE=cognito`. See [docs/google-sign-in.md](docs/google-sign-in.md) and [docs/gitops.md](docs/gitops.md).
