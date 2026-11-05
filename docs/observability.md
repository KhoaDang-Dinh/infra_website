# Observability and surviving an AZ failure

What each environment does when one availability zone fails, how you find
out, and where to look. Defined in `modules/observability/alarms.tf`,
`modules/network`, `modules/observability/dashboard.tf` and `deploy/k8s/base/workload.yaml`.

## One AZ down: what keeps working

Each environment uses two AZs.

| Part | During an AZ failure | Why |
|---|---|---|
| CloudFront, S3, DynamoDB, Cognito, EKS control plane | keep working | regional or global AWS services |
| ALB | keeps working | it has a node in each AZ and health-checks every pod |
| API pods | keep serving from the other AZ | spread over the zones (hard rule, `topologySpreadConstraints`), and a PodDisruptionBudget keeps at least one during drains |
| Lost pods | rescheduled after 30 seconds | toleration for an unreachable node cut from 5 minutes to 30s |
| AWS Load Balancer Controller | keeps registering new pods | one replica per zone; new API pods become Ready only once it registers them (readiness gate) |
| Lost node | replaced in the healthy AZ in a few minutes | the node group (an Auto Scaling group) keeps its desired size |
| Outbound access (Cognito sign-in, ECR pulls, AWS APIs, logs) | **prod:** keeps working. **dev:** lost in the other AZ if the NAT's AZ fails | prod has one NAT gateway per AZ (`nat_gateway_per_az`, ~$47/month more); dev keeps one to save cost |

What the ALB does by itself: a pod that stops answering is marked unhealthy
after 3 failed health checks, 10 seconds apart, and gets no more requests.
So an AZ failure shows to viewers as up to ~30 seconds of errors for the
requests that were going to that AZ, not as an outage.

Not covered: losing both AZs or the region, and capacity. With two nodes, an
AZ failure halves capacity until the replacement node is up; with no cluster
autoscaler, pods beyond what one node holds wait until then.

## Alarms

All alarms email `ALERT_EMAIL` (GitHub repository variable) through the SNS
topic `axoview-<env>-alerts`, once when they fire and once when they recover.
After an apply that creates the topic, AWS sends a confirmation email: click
it, or nothing is delivered. A rebuilt environment sends a new one. Without
`ALERT_EMAIL`, the alarms still change state and show on the dashboard.

| Alarm | Fires when | Usually means |
|---|---|---|
| `api-down` | no healthy API pod in the ALB for 2 minutes | `/api` is down for everyone (also during the first minutes of a fresh build) |
| `api-degraded` | fewer than 2 healthy API pods for 3 minutes | an AZ or node failure, crashing pods, a stuck rollout |
| `api-no-healthy-pod-<az>` | no healthy API pod in that AZ for 3 minutes | **an AZ failure**, or pods no longer spread |
| `api-5xx-rate` | over 5% of requests fail with 5xx in 3 of 5 minutes (minutes with at least 10 requests) | a bad release, a failing dependency |
| `api-latency` | p95 response time over 2 seconds for 5 minutes | overload, slow DynamoDB or S3, CPU throttling |
| `nodes-below-minimum` | fewer Ready nodes than the node group minimum for 5 minutes | a lost AZ or node not replaced yet, a Spot reclaim |
| `nodes-failed` | a node NotReady for 5 minutes | a node failure |
| `nat-<n>-errors` | a NAT gateway fails to allocate ports or drops packets | pods in that AZ lose outbound access |
| `canary-errors`, `canary-latency`, `canary-no-healthy-pod` (prod) | the follow-latest canary is worse than the stable pods | a bad release on the canary; **these also abort it** (docs/breaking-changes.md) |
| `api-crash-looping` | API containers in CrashLoopBackOff for 3 minutes | a release or config that crashes on start |
| `api-image-pull-failing` | API pods cannot pull their image for 5 minutes | a wrong or placeholder tag, no ECR access |
| `api-config-error` | API containers cannot be created from their config for 3 minutes | a missing ConfigMap, Secret or key |
| `api-oom-killed` | an API container killed for running out of memory | the memory limit is too low for the load |
| `deploy-smoke-test-failed`, `deploy-frontend-publish-failed` | an Argo CD PostSync Job failed (it stays until the next sync, so the alarm clears when a sync succeeds) | the release did not ship: the site keeps the old frontend |

| `ai-errors`, `ai-blocked-spike` (with `ai_nova_enabled`) | AI requests failing (5+ in 2 of 3 five-minute periods); 20+ requests blocked by the guardrail or tripwire in 15 minutes | Bedrock, guardrail or IAM failure; a prompt-injection or abuse attempt, or a guardrail that is too strict |
| `docs-index-failed` (with `ai_docs_search_enabled`) | The docs-index Job logged `axoview_docs_index result=failed` within the hour | The manual's vector index is stale or empty; search still works keyword-only. `reason=AccessDeniedException` on a first run: enable Cohere Embed model access in Bedrock for the account and region |
| `ai-agent-malformed` (with `ai_nova_enabled`) | Over 25% of the diagram assistant's agent turns in an hour (at least 5) proposed edits that all failed the operation contract | A model or prompt change broke the suggestion format: users get advice and an empty checklist |
| `mcp-errors`, `mcp-surge` (with `ai_docs_search_enabled`) | The public MCP endpoint failed 5+ requests (5xx) in 2 of 3 five-minute periods; more than 1,500 MCP tool calls in 5 minutes, twice in a row (`mcp_tool_calls_alarm_threshold`) | AI clients get errors; an agent stuck in a loop or abuse of the public endpoint (cost is capped per pod per day by `AI_MCP_DAILY_VECTOR_LIMIT`) |
| `site-app-down`, `site-api-down` (prod; dev only while its WAF allowlist is OFF) | Route 53 health checkers outside AWS cannot load the app shell or `/api/config` through CloudFront for 2 minutes | visitors are affected: CloudFront, S3, DNS, the certificate or the API; the ALB alarms cannot see the first four |

The container alarms read Container Insights' per-workload container states
(enhanced observability, the add-on's default); each description says where to
look. The AI alarms read metric filters on the API's redacted `ai.request`,
`ai.agent` and `mcp.request` log lines (`modules/observability/logging.tf` and
`agents.tf`, namespace `Axoview/AI/<env>`). The words they match are a contract
with the API: Axoview `docs/ai/observability.md`. The site
alarms live in us-east-1, where Route 53 publishes health check metrics, with
their own SNS topic: **confirm the second subscription email** once.

Cost: about $0.10 per metric in each alarm (~$2.60 a month for prod, ~$2.00 for
dev, plus ~$0.20 with AI chat on; the agent and MCP alarms add ~$0.40 and their seven filter metrics ~$2.10 at $0.30 each) and a few dollars a month for the two Route 53
health checks (HTTPS with string matching); SNS email is free at this volume.

## Dashboard

`<cluster>-observability` in CloudWatch. Beside the release, pod, ALB and
node widgets, two rows are for failures:

- **Alarms**: the state of every alarm above (the site alarms are in us-east-1; see the site widget).
- **Healthy API pods per AZ**: one line per AZ. A line at 0 is an AZ down, or
  pods that are not spread.

The **Container health** section, under the release history, is where to start
when a deployment does not show up:

- **API containers in a problem state now** (CrashLoopBackOff, image pull
  error, config error, start error, OOMKilled): all 0 when healthy; the same
  states **over time** beside it.
- **API pods**: ready, pending, failed, restarts.
- **Failed syncs and why**: the release reporter's `reason=`
  (`api_image_not_set`, `api_pods:<reason>`, `smoke_test_failed`,
  `frontend_publish_failed`).
- **Deployment steps**: the smoke test, the frontend publish and the release
  reporter, newest first. A failed sync also logs one `axoview_release_pod`
  line per API pod with its state, restarts, last exit and the kubelet's
  message (for example "0/2 nodes are available: Insufficient memory").
- **Important log lines**: errors, failures and warnings from Axoview and
  Argo CD (Image Updater included), with the matched word as `level`.

At the bottom, when they exist:

- **AI chat** (`ai_nova_enabled`): requests by result (ok, errors, blocked, rejected)
  and an hourly table of requests, p95 latency and tokens. No prompts or answers
  are logged.
- **Agents** (`ai_nova_enabled` or `ai_docs_search_enabled`): agent turns by
  outcome (suggested, malformed) and an hourly table of suggestions kept and
  dropped with p95 latency; MCP tool calls, empty results, rejected and failed
  requests, and a 24-hour table by tool, outcome and search mode (`keyword`
  means the pod's vector budget is spent or vectors are down); Bedrock
  invocations, throttles and client errors (account-wide: dev and prod share
  the account). Counts only: no pages, edits or queries.
- **Site from outside** (synthetic checks): Route 53 health status of the app
  shell and `/api/config`, 1 = healthy.

## Testing it

Run a drill on dev, never first on prod:

- **Free:** cordon and drain the nodes of one AZ
  (`kubectl drain <node> --ignore-daemonsets --delete-emptydir-data`), watch
  the per-AZ widget and the alarms, then uncordon.
- **Closer to a real outage:** AWS Fault Injection Service, scenario
  "AZ Availability: Power Interruption", about $0.10 per action-minute. It
  cuts the AZ's network and stops its instances.

Pass: `/api` keeps answering (a few seconds of errors at most),
`api-no-healthy-pod-<az>` and `api-degraded` fire and email you, and both
recover after the drill.
