# Cost

What one environment costs to run, where the money goes, what can be cut, and
what each migration tactic in [breaking-changes.md](breaking-changes.md) adds.

Region: `ap-southeast-1` (Singapore). Prices are on-demand list prices checked
in October 2026 (sources at the end); figures marked **~** are estimates.
Before relying on a number, check the AWS Pricing Calculator or Cost Explorer.
A month here is 730 hours.

## One environment, running all month

| Item | What drives it | Prod | Dev |
|---|---|---:|---:|
| EKS control plane | $0.10/h per cluster, standard support | $73.00 | $73.00 |
| Nodes, 2 x t3.medium | prod On-Demand $0.0528/h; dev Spot ~$0.021/h (moves with the market) | $77.09 | ~$30.66 |
| NAT gateways (prod: 1 per AZ, dev: 1) | $0.059/h each, plus per GB processed | $86.14 | $43.07 |
| ALB | ~$0.0252/h in Singapore, plus LCUs (small at this traffic) | ~$20 | ~$20 |
| Public IPv4 addresses | $0.005/h each: 2 for the ALB, 1 per NAT gateway | $14.60 | $10.95 |
| Node disks | 2 x 20 GB gp3, ~$0.096/GB-month | ~$3.84 | ~$3.84 |
| CloudWatch | Container Insights (billed per observation), container logs, alarms (~$1.40 prod, ~$1.20 dev) | ~$11–26 | ~$11–26 |
| WAF | $5 per web ACL + $1 per rule + $0.60 per million requests | — | ~$6 |
| CloudFront | free tier: 1 TB and 10 M requests a month | ~$0 | ~$0 |
| DynamoDB, S3, Cognito, Lambda, Athena, Glue, log delivery | pay per use; Cognito is free under 10,000 monthly users | ~$1–3 | ~$1–3 |
| **Total** | | **~$290–305** | **~$200–215** |
| **Per hour** | | **~$0.41** | **~$0.28** |

Shared, whichever environments are up:

| Item | Cost |
|---|---:|
| Route 53 hosted zone | $0.50 / month |
| Secrets Manager (`axoview/google-oauth`) | $0.40 / month |
| ECR images, Terraform state and artifact buckets | ~$1 / month (grows with images; add an ECR lifecycle rule) |
| Self-hosted EC2 runner | depends on its instance type; it runs whenever the instance is on |

### The fixed floor

EKS, NAT, the ALB and its IPv4 addresses cost **about $145 a month per
environment before a single request is served** (prod ~$195, with its second
NAT gateway for surviving an AZ failure). That is 60–70% of the bill, so
traffic barely moves the total; the number of environments and the hours they
are up do.

That is why destroying when idle works so well here: dev for 40 hours a week
costs about $0.28 x 173 h = **~$48 a month** instead of ~$205.

## Ways to spend less

Ordered by saving per hour of work. None of these are applied.

| Lever | Saving per month | Trade-off |
|---|---:|---|
| Keep destroying dev when it is idle | up to ~$155 | a rebuild takes about 25 minutes |
| Replace dev's NAT gateway with a NAT instance (t4g.nano running fck-nat) | ~$39 | one small instance you patch yourself; no AWS-managed failover |
| Set retention on the Container Insights log groups (the add-on creates them; check they are not "Never expire") | grows over time | logs older than the retention period are gone |
| Graviton nodes (t4g.medium) | ~$15 (prod) | images must be built for arm64 as well (multi-arch build in Axoview) |
| Compute Savings Plan, 1 year, for prod's nodes | ~20–30% of the node line | a commitment; only worth it if prod stays up all year |
| Spot for prod's nodes, with 2 or more instance types | ~$45 | a node can be reclaimed at 2 minutes' notice; keep min 2 and add a PodDisruptionBudget for the API |
| One EKS cluster for dev and prod (namespaces) | ~$130–150 | loses the isolation this repo is built on: a dev mistake can take prod down |
| Run the API on ECS Fargate or App Runner instead of EKS | most of the floor | a different platform; Argo CD, the TargetGroupBinding and the dashboard would be redone |

Two traps:

- **EKS extended support costs $0.60/h ($438/month) per cluster**, six times the
  standard price. It starts automatically 14 months after a Kubernetes version
  is released. Upgrade before that date.
- **VPC interface endpoints instead of NAT cost more here, not less.** Each
  costs per hour per AZ. ECR (2), STS, CloudWatch Logs and SSM in 2 AZs come to
  roughly double the NAT gateway. The free gateway endpoints for S3 and
  DynamoDB are already in place.

## What migration tactics cost

The extra spend while a change is in flight, on top of the environment's
normal cost. Target groups have no hourly charge; the costs come from extra
pods, nodes and clusters.

| Tactic | Extra while it runs | Typical duration | Extra cost |
|---|---|---|---:|
| Rolling update with the ALB readiness gate (today's default) | 1 surge pod | minutes | $0 |
| Replica canary (1 pod of the new version among the old) | 1 pod | hours | $0, fits on the current nodes |
| Weighted canary on the ALB (`api_canary_image` / `api_canary_weight`: two target groups, listener weights) | 1 canary pod | hours to a day | $0 if it fits, else 1 node: ~$1.27/day |
| Pod-level blue/green (full second Deployment, flip the weight) | 2–6 pods | a day | ~$1.27–2.54/day for 1–2 extra nodes |
| Node-group blue/green (new node group, drain the old) | 2 nodes | 1–2 hours | < $1 |
| Cluster blue/green in the same VPC | EKS cluster + 2 nodes | 1–3 days | ~$0.21/h, about **$5/day** |
| Full environment blue/green (new VPC, NAT, ALB, cluster, cutover by DNS or CloudFront origin) | a second environment | 1–3 days | ~$0.41/h, about **$10/day** |
| CloudFront continuous deployment (staging distribution) | requests are billed like the primary's | hours to days | ~$0 at this traffic |

Compare those numbers with the cost of the alternative. Even the most expensive
tactic, a full blue/green environment kept for two days (~$20), costs less than
one afternoon of prod being down for real users. Today's outage cost nothing
only because prod has no users yet.

## Cost checks in CI

[Infracost](https://github.com/infracost/infracost) (open-source CLI, Apache
2.0) prices the Terraform itself, so a change's cost is visible before it is
applied:

- **Pull requests** (`.github/workflows/cost-estimate.yml`): the monthly cost of
  dev and prod on the base branch and with the change, from the `.tf` files
  (no AWS access needed). It writes the difference to the run summary and to
  one pull request comment, updated on every push. It never blocks a merge.
- **Every apply** (`plan-cost.sh` in Apply infrastructure): the cost before
  and after the real plan, as a notice and in the run summary. With
  `migration_mode` plan-only you see it without applying anything.

Setup: create a free API key at infracost.io and store it as the repository
secret `INFRACOST_API_KEY`. Without it both steps pass with a notice. Only the
attributes needed for pricing are sent to Infracost's price API; the
Infracost Cloud dashboard upload is off.

What it cannot see, so the CI number runs lower than the bill:

- **Usage**: NAT traffic, ALB load, CloudFront traffic, logs, DynamoDB and S3
  requests come from the assumptions in `infracost-usage.yml`. Update them
  when traffic grows.
- **Resources made outside Terraform**: the Container Insights metrics and log
  groups the add-on creates, and anything Kubernetes creates.
- **Spot prices** move with the market; dev's node line is an estimate.

For what the cluster spends day to day per namespace and pod,
[OpenCost](https://www.opencost.io/) is the open-source tool. It runs in the
cluster and needs Prometheus, which would take memory from prod's two small
nodes, so it is not installed.

## Watching the bill

Dev and prod share one AWS account and AWS bills per account, so these are account-wide and live in
the **prod** stack (`cost_controls_enabled`, `modules/cost/cost.tf`). They email
`ALERT_EMAIL`; without it nothing is created.

| Control | Default | Emails at |
|---|---|---|
| AWS Budget, whole account (`monthly_budget_usd`) | $600 a month (dev ~$200 + prod ~$300 + room) | 80% of actual, 100% of forecast |
| AWS Budget, Amazon Bedrock only (`bedrock_monthly_budget_usd`) | $25 a month | 50% and 100% of actual |
| Cost Anomaly Detection, per AWS service | daily summary | anomalies of $10 or more |

- The first two budgets are free. Anomaly detection is free.
- An account holds only one AWS-services anomaly monitor. If yours already has one (Cost Explorer →
  Cost Anomaly Detection), set the repository variable `COST_ANOMALY_MONITOR_ARN` to its ARN and the
  subscription attaches to it instead of creating one.
- API request quotas bound how many AI calls are made, not what they cost; the Bedrock budget is the
  money warning.
- Docs search (`ai_docs_search_enabled`, `modules/ai/docs_search.tf`) adds an S3 Vectors index of about 52
  vectors (cents a month) and one Cohere embedding call per search. The docs-index Job re-embeds
  only changed sections, so a release that leaves the manual alone costs nothing. Public MCP
  searches stop embedding after `AI_MCP_DAILY_VECTOR_LIMIT` per pod per day (default 2,000) and
  continue keyword-only. The embedding calls bill under Amazon Bedrock, so the Bedrock budget
  covers them.
- To split dev from prod in Cost Explorer, activate the `Environment` tag as a cost allocation tag in
  Billing (every resource is tagged by the providers).
- **Cost Explorer**: group by service. CloudWatch is the line most likely to drift; log retention
  (`modules/cluster/logs.tf`) now caps its storage part.

## Sources

- [EKS control plane pricing (cloudburn.io, 2026)](https://cloudburn.io/blog/amazon-eks-pricing)
- [t3.medium in ap-southeast-1, On-Demand and Spot (DoiT)](https://www.doit.com/compute/spot/ap-southeast-1/t3.medium)
- [ap-southeast-1 NAT, egress and public IPv4 prices (egresscost.com)](https://egresscost.com/aws/ap-southeast-1)
- [Elastic Load Balancing pricing (AWS)](https://aws.amazon.com/elasticloadbalancing/pricing/)
- [CloudWatch pricing overview (spendark.com, 2026)](https://spendark.com/blog/aws-cloudwatch-costs/)
- [Container Insights billing model (AWS docs)](https://docs.aws.amazon.com/en_us/AmazonCloudWatch/latest/monitoring/ContainerInsights.html)
