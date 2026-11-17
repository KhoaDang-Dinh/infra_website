# Breaking changes: how to migrate infrastructure without downtime

A breaking change replaces something that traffic or data depends on: a target
group, a listener, the Service the ALB points at, a CloudFront behaviour, a
DynamoDB key, the cluster itself. Done in one apply, it has no way back. Done
in steps, a failure at any step leaves the old path serving.

The cost of each tactic is in [cost.md](cost.md#what-migration-tactics-cost).
The pipeline's own controls (the migration guard, plan-only and the API canary)
are in [Migration controls on Apply infrastructure](#migration-controls-on-apply-infrastructure).

## The rule: expand, migrate, contract

Every tactic below follows the same three steps, each its own release:

1. **Expand.** Add the new path next to the old one. Users see no change.
   Prove the new path works: healthy targets, smoke test, dashboards.
2. **Migrate.** Move traffic (or reads, or users) to the new path, in steps
   you can undo with one change.
3. **Contract.** Once nothing uses the old path, remove it in a later release.
   Nothing references it any more, so the delete cannot fail with
   `ResourceInUse`.

If a step fails, you stop there. The previous step is still serving.

## Choose the tactic

| Change | Tactic | Undo |
|---|---|---|
| New API image or config | Rolling update with the ALB readiness gate (the default) | Revert the promote PR |
| Risky API release (new auth, new storage path) | **Canary**: replica-based, or weighted target groups | Set the canary weight to 0 |
| ALB target group, listener, Service type, health check port | **Expand/contract** with a weighted listener | Set the weights back |
| Node instance type, AMI, Spot or On-Demand | **Node-group blue/green** | Uncordon the old group |
| EKS minor upgrade (1.x to 1.x+1) | In place: control plane, then add-ons, then nodes (rolling) | None for the control plane; rehearse on dev first |
| Several EKS versions at once, CNI or networking change | **Cluster blue/green** in the same VPC | Set the weights back to the old cluster's target group |
| VPC, subnets, region | **Full environment blue/green** | Point DNS or the CloudFront origin back |
| CloudFront behaviours, functions, cache policies | **CloudFront continuous deployment** | Turn the policy off |
| DynamoDB key or schema | **Dual write, backfill, switch reads, contract** | Switch reads back |
| Cognito user pool | Never replace it: `prevent_destroy`. If you must, migrate users with a Migrate User Lambda trigger | — |

## Rolling update with the readiness gate (the default)

What runs today: `maxSurge: 1`, `maxUnavailable: 0`, and every API pod carries
the readiness gate `target-health.elbv2.k8s.aws/axoview-api`, so a new pod
counts as Ready only once the ALB sees it healthy. An old pod is removed only
after its replacement takes traffic.

It protects against a new version that never becomes healthy. It does not
protect against one that is healthy but wrong, such as a bug in sign-in. That
is what a canary is for.

## Canary

Send a small share of real traffic to the new version, compare its errors and
latency with the old one, then widen or abort.

### Replica canary (free, coarse)

Run one pod of the new version among the old ones. With least outstanding
requests, it gets about 1/N of the traffic (1 of 3 pods is about 33%). There
is nothing to set up, but the share is coarse and the canary pod is not easy
to tell apart on the dashboard.

Argo Rollouts automates this with steps (`setWeight`, `pause`) and an analysis
template that reads CloudWatch metrics. Its ALB traffic routing needs an
Ingress, which this repo does not use, so it would run replica-based here.

### Weighted target groups (precise): built in

Two Deployments (`axoview-api` and `axoview-api-canary`), each with its own
Service and TargetGroupBinding, each bound to its own target group. The
listener splits traffic by weight. This is what the `api_canary_image` and
`api_canary_weight` inputs drive (see the runbook below); the listener in
`modules/edge/edge.tf` is, in short:

```hcl
variable "api_canary_weight" {
  type    = number
  default = 0 # 0..100; the canary's share of /api traffic
}

resource "aws_lb_listener" "https" {
  # ...
  default_action {
    type = "forward"
    forward {
      target_group {
        arn    = aws_lb_target_group.api_pods.arn
        weight = 100 - var.api_canary_weight
      }
      target_group {
        arn    = aws_lb_target_group.api_canary.arn
        weight = var.api_canary_weight
      }
    }
  }
}
```

While traffic is split, ALB group stickiness keeps each viewer on the version
it first got, so a session never alternates between versions.

Steps: 0, then 5, 25, 50 and 100, holding each one for long enough to see
real traffic (15–60 minutes at low traffic). At 100, promote the canary's
image to the main Deployment and set the weight back to 0.

**Abort when**, measured on the canary's target group (`AWS/ApplicationELB`,
dimensions `LoadBalancer` and `TargetGroup`):

- `HTTPCode_Target_5XX_Count` per request is above the stable group's rate
  plus 1 percentage point, for 5 minutes
- `TargetResponseTime` p95 is more than 1.5x the stable group's
- `UnHealthyHostCount` is above 0 for 2 minutes

Put these as CloudWatch alarms, and roll back by setting the weight to 0.

## Blue/green

Run the complete new version (green) next to the old (blue), switch all
traffic at once, and keep blue running until you are sure. It switches faster
than a canary and rolls back faster, but tests nothing on real traffic before
the switch.

### Pod level

The same two-target-group setup as the weighted canary, with weights 100/0
then 0/100. Keep blue scaled up for a few hours after the switch; rolling back
is just setting the weights back.

### Node group

Add a second node group with the new instance type or AMI. Cordon the old
nodes, then drain them one at a time. The readiness gate keeps the API
serving; add a PodDisruptionBudget (`minAvailable: 1`) for the API first, so a
drain can never evict both pods at once. Delete the old group in the next
release.

### Cluster

For changes an in-place upgrade cannot do safely. Build a green EKS cluster in
the same VPC, install the AWS Load Balancer Controller and Argo CD there, and
bind its API pods to a new target group (`api_green`) on the same ALB. Then:

1. Smoke-test green directly (port-forward, or a listener rule matching a test
   header such as `X-Axoview-Cluster: green`).
2. Shift the listener weights: 0/100 to 10/90, then 50/50, then 100/0.
3. Keep blue for a day, then delete it and its target group.

The ALB, CloudFront, Cognito and the data stay in place; only compute moves.

### Full environment

For a VPC, subnet or region change. Build the new environment as a separate
stack and move users at the edge, either by switching CloudFront's `/api/*`
origin or with Route 53 weighted records. Data stores have to be shared or
migrated first (see Data below), which is why this is the most expensive
tactic.

## Edge: CloudFront continuous deployment

For changes to the distribution itself: behaviours, the router function,
cache policies, origins. Create a **staging distribution** (Terraform:
`aws_cloudfront_distribution` with `staging = true`, plus an
`aws_cloudfront_continuous_deployment_policy`) and route to it either:

- **by header**, for you only: requests carrying `aws-cf-cd-<name>: <value>` go
  to staging; or
- **by weight**, for a share of real viewers (at most 15%), with optional
  session stickiness.

When it looks right, promote the staging config to the primary. Some
distribution features are not supported on staging distributions, so read
the AWS restrictions before you plan around it.

## Data

Stateful changes are the ones a rollback cannot undo, so they always go
through expand, migrate and contract:

1. **Expand.** Create the new table, index or key format. The code writes
   both old and new (dual write) and still reads old.
2. **Backfill.** Copy existing items into the new shape with an idempotent
   script that can be re-run.
3. **Migrate.** Read new and compare with old for a while, then read new only.
4. **Contract.** Stop writing old; delete it in a later release, after a backup.

Point-in-time recovery on the DynamoDB table and versioning on the data bucket
make step 4 recoverable. Never put a destructive data change in the same
release as the code that depends on it.

## Guardrails in this repo's pipeline

| Guardrail | What it stops | State |
|---|---|---|
| **Migration guard**: fail the apply when the plan deletes or replaces a protected type, unless an explicit input names it | today's 09:40 apply, before it touched anything | in place: `migration_mode` |
| **Plan-only runs**: plan, guard report and cost, with nothing applied | surprises in a prod plan | in place: `migration_mode` plan-only |
| `create_before_destroy` + `name_prefix` on target groups | `ResourceInUse` when a target group must be replaced | proposed |
| `prevent_destroy` on the Cognito pool, DynamoDB table and data bucket; deletion protection where AWS has it | losing users or data to a plan mistake | ALB deletion protection only |
| `moved`, `import` and `removed` blocks instead of scripts | migrations hidden from the plan (CLI changes like `modify-listener`) | use for new changes |
| Rehearse on dev **from prod's state**: same `main` commit and release pin, then apply the change | an upgrade path that differs from a fresh build | manual |
| Verify before switching traffic, not after | a cutover onto targets that never turn healthy | in place for the canary (`canary-precheck.sh`); proposed for target group swaps |
| Never cancel a running apply; one apply per environment at a time | resources created but not recorded in state | the concurrency group exists |
| Write the rollback down before starting | improvising under pressure | manual |

## Migration controls on Apply infrastructure

Six optional inputs on **Apply infrastructure**, for dev and prod alike:

| Input | Values | What it does |
|---|---|---|
| `migration_mode` | `safe` (default) | The migration guard (`.github/scripts/terraform/plan-guard.sh`) fails the run before the apply when the plan deletes or replaces a protected resource: ALB, listener, target groups, CloudFront, Cognito pool and client, DynamoDB, S3 buckets, EKS cluster and node group, VPC, subnets. |
| | `plan-only` | Plan, guard report and cost estimate only. Nothing is applied, the pre-apply migrations (which change AWS) are skipped, and the argocd job does not run. Use it before every risky prod change. |
| | `allow-replace` | Like `safe`, but the addresses in `allow_replace` may be deleted or replaced. Any other protected one still fails the run. |
| `allow_replace` | addresses, comma separated | Exactly as the guard prints them, e.g. `module.environment.module.edge.aws_lb_target_group.api_pods`. An address the plan does not touch gets a warning. |
| `allow_migrate` | `false` (default), `true` | EKS node groups may be deleted or replaced, in any `migration_mode`, without listing them in `allow_replace`. For a node architecture switch (`DEV_/PROD_NODE_ARCHITECTURE`, t4g <-> t3), which replaces every node group: expect downtime until the new nodes are ready. Every other protected resource stays guarded. |
| `existing_resources` | `adopt-safe` (default) | Before the plan, `.github/scripts/terraform/adopt-existing.sh` looks up every resource the plan would create in AWS. One that already exists (left by an interrupted apply or a lost state, a log group kept by a destroy, something made in the console) is **reused** through an import block in this plan when Terraform can then manage all of it: the plan shows it as imported and updates it to the configuration in place. One that cannot be reused that way stops the run, listed in the summary: an IAM role with policies the configuration does not define, a bucket name another account owns. AWS lookup errors stop the run too, never read as "absent". |
| | `replace-unsafe` | Like `adopt-safe`, but unsafe IAM roles are deleted first (policies detached, then the role), so this apply creates them as configured. Anything it cannot delete still stops the run. Plan-only never deletes. |
| `api_canary_image` | a backend tag (dev: `dev-<sha>` or `master-<sha>`) | Manual mode only: deploys one canary API pod with that image next to the stable pods. Only allowed with weight 0. Empty keeps the current canary. Refused in prod, whose canary follows the latest release (below). |
| `api_canary_weight` | `keep` (default), 0, 5, 10, 25, 50, 100 | Percent of `/api` the ALB sends to the canary. Above 0 only when the canary target group has a healthy target. **Manual mode (dev):** `keep` means 0, which sends everything to stable and removes the canary, so any plain apply ends a canary. **Follow-latest (prod):** the weight is a stored setting; `keep` leaves it, a number changes it. |

Every run writes what it reused (address and import ID), the guard's table of
deletes and replacements, and (with
`INFRACOST_API_KEY` set) the cost before and after the plan, to the run
summary.

### Canary runbook

1. **Deploy, no traffic.** Apply infrastructure with `api_canary_image` =
   the release tag, `api_canary_weight` = 0. The argocd job copies the stable
   Deployment as `axoview-api-canary` with the new image, binds it to the
   canary target group, and waits until the ALB sees it healthy.
2. **Shift.** Run again with the image empty and weight 5, then 25, then 50,
   then 100. Each run checks the canary is healthy before Terraform changes
   the listener. Between steps, watch the dashboard's canary lines (requests,
   5xx, healthy pods, p95) against the stable ones.
3. **Abort** at any point: run with weight 0. Traffic returns to stable in
   that apply, and the canary is removed.
4. **Finish.** Merge the promote PR for the same release (stable pods roll
   to it), then run with weight 0 to remove the canary.

### Canary that follows the latest release (prod)

Prod runs with `canary_follow_latest = true` (`envs/prod/main.tf`). Set a weight
once, and every new release is tried on that share of real traffic before you
promote it:

```
Push images to ECR (master-<sha>)
   │  within 15 min: Prod canary workflow (prod-canary.sh follow)
   ▼
canary pod rolls to the new build ──► healthy in the ALB? ── no ──► rolled back, build marked failed
   │ yes
   ▼
serves the stored weight (say 10%) ──► canary alarm? ── yes ──► abort Lambda: weight 0 at once, email
   │ no, for CANARY_BAKE_MINUTES (60) with ≥ CANARY_MIN_REQUESTS (50) requests
   ▼
Promote dev to prod (release=<tag>) opens the promotion PR ──► you merge it ──► stable pods roll
```

- **Turn it on:** apply prod once as usual. That creates the canary on the
  newest master build at 0%. Once it is healthy, run Apply infrastructure for
  prod again with `api_canary_weight` = 5 or 10.
- **What moves it:** the **Prod canary** workflow runs every 15 minutes on the
  self-hosted runner. It rolls the canary to each new `master-<sha>` in ECR.
  The rollout adds the new pod before removing the old one, and a pod is Ready
  only once healthy in the ALB, so the share never lands on a broken pod. A
  build that is not healthy in 10 minutes is rolled back, marked `failed`, and
  not retried.
- **Auto-abort:** three alarms compare the canary with the stable pods:
  `canary-errors` (5xx rate over 2 points above stable's, 3 of 5 minutes),
  `canary-latency` (p95 over 1 s and over twice stable's, 5 minutes) and
  `canary-no-healthy-pod` (traffic routed to a canary with no healthy pod).
  Each invokes the `axoview-prod-canary-abort` Lambda directly, which sets the
  listener to 100/0 at once, stores weight 0 (so later applies keep it there),
  records the release as aborted (never proposed) and emails you. The canary
  keeps following new builds with no traffic until you raise the weight again,
  which also clears the abort record.
- **Auto-promote:** once a release has served at a weight above 0 for
  `CANARY_BAKE_MINUTES` (repository variable, default 60) with no canary alarm
  since, and at least `CANARY_MIN_REQUESTS` (default 50) requests, the workflow
  starts **Promote dev to prod** with `release=<tag>`, which checks both images
  exist and opens the promotion PR. Merging it is still your approval. A
  release is proposed once; the bake restarts whenever the release or the
  weight changes.
- **State** lives in SSM under `/axoview/prod/canary/`: `weight`, `image`
  (served release; its change time starts the bake), `aborted`, `promoted`,
  `failed`.
- **Turn it off for a while:** weight 0. To remove it, set
  `canary_follow_latest = false` for prod and apply.

What a canary shares with stable: the runtime ConfigMap, the ServiceAccount
(so the same S3 bucket, DynamoDB table and Cognito pool) and the frontend
files on S3. A release whose API or data format the current frontend or
stable pods cannot handle is not a canary candidate; use expand, migrate,
contract for it first.

## Worked example: the ALB pod target group, done in steps

What was shipped as one change (the move to pod targets with least outstanding
requests) would have been three releases:

| Release | Change | If it fails |
|---|---|---|
| 1. Expand | Add `api_pods`, the controller, its IAM role and the TargetGroupBinding, plus the SG rule for port 3001. The listener stays on the node target group. The argocd job waits until `api_pods` has healthy targets. | Prod still serves through the node group; fix and re-run. |
| 2. Migrate | Listener weights `api`/`api_pods`: 90/10, then 50/50, then 0/100, watching 5xx and p95 per target group. | Set the weights back to 100/0. |
| 3. Contract | Remove the node target group, the NodePort and the 30080 rules. Nothing references them, so the delete succeeds. | Nothing user-facing changes. |

The unhealthy pods that failed today's prod deploy would have stopped release
1, with prod still serving, instead of failing after the cutover.

## Checklist for a prod change

- [ ] Which tactic, and why (see "Choose the tactic")
- [ ] Rehearsed on dev from prod's current state
- [ ] Plan read: the `add / change / destroy` line, and every destroy explained
- [ ] Rollback written down, and it is one change
- [ ] Abort criteria and the dashboard widgets that show them
- [ ] Old path kept until the next release
