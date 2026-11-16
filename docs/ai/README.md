# Axoview AI infrastructure — Phase 0 baseline (2026-10-29)

Status: stages 2 (Nova chat), 4 (page suggestions, recommend-only) and the public-docs part of 6 (manual search, public MCP) are built and opt-in; see the table.

## Current baseline
CloudFront static S3 + /api/* ALB -> private EKS Pod Identity, authenticated server and S3/DynamoDB workspace storage; Cognito per environment; immutable backend images, Argo CD, and dev-to-prod release promotion. Existing API deployment min 2/max 6 replicas, 100m/128Mi requests and 500m/512Mi limits; review resource fit before streaming/model workloads. No Bedrock IAM grant, vector index, SQS AI worker, or MCP OAuth service currently deployed.

## Delivery dependencies
| Stage | Infra change |
| --- | --- |
| 0 | These contracts and safety gates only; no Terraform apply |
| 1 | None (mock UI), optional disabled config exposure from backend |
| 2 | **Built, opt-in** (`ai_nova_enabled`, off in both environments; `modules/ai/ai.tf`): a Bedrock guardrail (content filters + prompt attack) and its pinned version, an API grant for exactly the configured Nova model (`apac.amazon.nova-lite-v1:0`: ap-southeast-1 has no in-region Nova Lite) and that guardrail, the model/guardrail IDs via SSM to the API, and DynamoDB TTL on `expiresAt` (always on). Cost and errors: the Bedrock budget (`modules/cost/cost.tf`, prod) and the AI error / blocked-request alarms (`modules/observability/alarms.tf`). `modules/ai/tests/ai.tftest.hcl` checks the grant stays this narrow (Terraform check, **Module tests**) |
| 3 | SSE CloudFront/ALB non-buffering/timeout tests; monitoring; durable run-state storage |
| 4 | **Page suggestions built** (no new AWS resources): `AI_DIAGRAM_CONTEXT` (repository variables `DEV_AI_DIAGRAM_CONTEXT` / `PROD_AI_DIAGRAM_CONTEXT`, unset = on for dev, off for prod) sets the API's `AI_DIAGRAM_CONTEXT_ENABLED`, only while live Nova chat is on. The user ticks "Include this page"; the page description goes through the same guardrail and model grant, is never stored, and the assistant only recommends (Axoview ADR 0052 addendum 2026-11-04). Cost: up to ~24 KB more guardrail text and 1,200 output tokens per such message, inside the daily request caps and the Bedrock budget. Later: permission-aware retrieval via existing S3/DynamoDB |
| 5 | MCP /api/mcp routing, OAuth issuer/protected resource /.well-known discovery, consent and revocation storage |
| 6 | **Public docs built** (`ai_docs_search_enabled`, off by default; `modules/ai/docs_search.tf`): an S3 Vectors bucket and index of the user manual (Cohere Embed Multilingual v3, 1024 floats, cosine), the docs-index PostSync Job (`deploy/k8s/base/docs-index.yaml`) with its own write role, and query-only access for the API. The public MCP endpoint (`AI_MCP_DOCS`, on for dev and off for prod by default) serves the same manual. Metrics: `docs_index_failed`, `docs_index_ok`, `mcp_requests` (alarm `docs-index-failed`). Still to come: private workspace indexing, with deletion/revocation handling |
| 7 | SQS + worker role only when durable multi-step agents justify them; audit and approval storage |
| 8 | GitOps dev, load/security tests, canary and gated promotion |

## Feature flags
The Axoview backend accepts `AI_CHAT_ENABLED`, `AI_GUEST_ENABLED`, `AI_DIAGRAM_CONTEXT_ENABLED`, `AI_MCP_ENABLED`, `AI_RAG_ENABLED`, `AI_AGENT_WRITE_ENABLED`, all default **false**. `argocd-bootstrap.sh` writes every one explicitly into `axoview-runtime-config` (`.github/scripts/deploy/bootstrap/ai-settings.sh`, tested by `.github/scripts/deploy/tests/ai-settings/run.sh`): chat and guests from `AI_ASSISTANT`, diagram context from `AI_DIAGRAM_CONTEXT`, the public manual MCP endpoint (`AI_MCP_DOCS_ENABLED`) from `AI_MCP_DOCS`, and the docs index settings (`AI_DOCS_VECTOR_BUCKET`, `AI_DOCS_VECTOR_INDEX`, `AI_EMBED_MODEL_ID`) from SSM when `ai_docs_search_enabled` is on. AI agents (`AI_MCP_ENABLED`, `AI_AGENT_WRITE_ENABLED`) come from `AI_AGENTS` (repository variables `DEV_AI_AGENTS` / `PROD_AI_AGENTS`; unset = on for dev, off for prod; needs accounts): outside agents sign in through Axoview's OAuth server and use the workspace MCP server (`/api/mcp/workspace`), and with page suggestions the in-app assistant may make a change once its person approves it (Axoview ADR 0059). CloudFront sends `/.well-known/oauth-*` and `/.well-known/openid-configuration/*` to the API for OAuth discovery (`modules/edge/edge.tf`). No new AWS resources: OAuth state is small JSON objects in the data bucket. RAG over private data stays false until its stage ships. Model routing (Axoview ADR 0061) is `ai_model_routing_enabled` (repository variables `DEV_AI_MODEL_ROUTING_ENABLED` / `PROD_AI_MODEL_ROUTING_ENABLED`, off by default, needs `ai_nova_enabled`): Terraform also grants the API `ai_strong_model_id` (`apac.amazon.nova-pro-v1:0`) and publishes it to SSM, and its presence there makes the argocd job set `AI_MODEL_ROUTING_ENABLED=true` and `AI_BEDROCK_STRONG_MODEL_ID`. The API then sends harder messages to it and falls back to the configured model if it fails. Before switching on, check the profile is offered from the region: `aws bedrock get-inference-profile --region <region> --inference-profile-identifier apac.amazon.nova-pro-v1:0`. Never use client /api/config booleans as authorization.

## Security and rollout
- Allow only least-privilege EKS Pod Identity IAM; no static AWS keys or wildcards for Bedrock actions.
- OAuth MCP scopes and grant revocation must be enforced per client, not per visual provider family.
- Existing view-only snapshots cannot grant access to private workspaces; authorization is checked after RAG retrieval.
- Guest public inference requires budget limit/rate-limit, cost alarms, logs and emergency shutoff before enabled.
- SSE observability should track active streams, run duration, token usage, 4xx/5xx, retry, ALB and CloudFront timing. Existing diagram sync SSE stays separate.
- Use `docs/breaking-changes.md`: expand -> migrate -> contract, plan-only before stateful changes; no Cognito/S3/DynamoDB replacement.
- Canary through the existing api_canary_weight controls; guard against incompatible old API/frontend during split traffic.
- Rollback: set feature flags false, stop AI traffic, release old immutable image if necessary. No destructive rollback of conversations or diagram formats.

## User actions before enabling later stages
1. Verify Bedrock Nova model access and chosen AWS region in **dev** (no model ID committed here).
2. Decide guest inference budget and maximum token/concurrency per actor; keep guests disabled until WAF/rate enforcement works.
3. Choose data retention and privacy notice for sending diagrams to models, before Phase 4.
4. Verify each external MCP client supports the planned OAuth discovery/registration flow, before Phase 5.
5. Review Terraform plan and costs before approving new AWS resources.

## Turning on live chat (Stage 2)
1. Merge the Axoview phase 2 API (PR #39). Until the API has a model and a guardrail it reports `ai.liveChat: false` and the assistant keeps its mock preview, so the order does not matter.
2. Set the repository variable `DEV_AI_NOVA_ENABLED=on` and run Apply infrastructure for dev. The plan adds the guardrail, its version, the API's Bedrock policy and three SSM parameters; the argocd job logs `AI assistant in dev: on, live Nova chat (...)` and restarts the API once.
3. Check that the account has access to Amazon Nova Lite in the APAC regions (Bedrock console, Model access) and that a signed-in message gets an answer; a 503 with `AccessDenied` in the API log means model access or the IAM grant is missing.
4. Prod stays off (`PROD_AI_NOVA_ENABLED` unset) until the privacy/retention sign-off and cost alarms in the checklist are done.



## GitHub repository switches

Set these under Settings → Secrets and variables → Actions → Variables.
Use `on` or `off`. The workflow converts the three Terraform switches to
booleans and also accepts existing `true`/`false` values. Unset Terraform
switches default to off.

| Feature | Dev variable | Prod variable | Enable value |
|---|---|---|---|
| Sign-in and workspaces | DEV_ACCOUNTS | PROD_ACCOUNTS | on |
| Assistant UI | DEV_AI_ASSISTANT | PROD_AI_ASSISTANT | on |
| Live Nova chat | DEV_AI_NOVA_ENABLED | PROD_AI_NOVA_ENABLED | on |
| Page context and suggestions | DEV_AI_DIAGRAM_CONTEXT | PROD_AI_DIAGRAM_CONTEXT | on |
| Workspace MCP and approved agent edits | DEV_AI_AGENTS | PROD_AI_AGENTS | on |
| Public manual MCP | DEV_AI_MCP_DOCS | PROD_AI_MCP_DOCS | on |
| Stronger-model routing (optional) | DEV_AI_MODEL_ROUTING_ENABLED | PROD_AI_MODEL_ROUTING_ENABLED | on |
| Vector manual search (optional) | DEV_AI_DOCS_SEARCH_ENABLED | PROD_AI_DOCS_SEARCH_ENABLED | on |
| Product analytics collection (optional, also requires browser consent) | DEV_PRODUCT_ANALYTICS | PROD_PRODUCT_ANALYTICS | on |

Run Apply infrastructure with branch/target dev for development.
Production uses branch main, target prod, and confirm_prod=PROD.
An explicit ai_nova_enabled, ai_model_routing_enabled, or ai_docs_search_enabled
in the S3 tfvars overrides the corresponding repository switch. Those Terraform
inputs remain boolean true/false.
