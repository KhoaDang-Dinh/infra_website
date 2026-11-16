# Traffic analytics (CloudFront access logs)

Each environment logs every request CloudFront serves and makes it queryable in
Athena. No application code is involved, and nothing runs in the cluster.

```text
CloudFront (standard logging v2, Parquet, delivered every few minutes)
  -> S3  axoview-<env>-traffic-<account>/cloudfront/yyyy/MM/dd/HH/
  -> Glue table  axoview_<env>_traffic.cloudfront_logs  (partition projection, no crawler)
  -> Athena workgroup  axoview-<env>-traffic  (1 GB scan cap per query, saved queries)
```

Defined in `modules/edge/traffic_logs.tf` and `modules/edge/traffic_queries.tf`.

## Using it

Athena console -> Query editor -> workgroup **axoview-<env>-traffic** -> **Saved
queries**. Each covers the last 30 days:

| Query | Answers |
|---|---|
| `daily-traffic` | page views, visitors, landing-page and app visitors, shared-diagram views per day |
| `landing-to-app` | of the visitors who saw the landing page, how many opened the app that day |
| `top-referrers` | which sites send visitors (Reddit, GitHub, a blog post...) |
| `countries` | visitors and page views by country |
| `top-pages` | most viewed pages; share links grouped as `/display/*` |
| `devices-and-browsers` | desktop / mobile / tablet and browser |
| `api-health` | `/api/*` requests, 4xx, 5xx and p95 response time per day |

Filter on `dt` (a string `yyyy/MM/dd`, UTC) so Athena reads only those days:
`WHERE dt >= '2026/10/01'`. Without it a query reads every day still stored.

**Visitors are approximate:** a visitor is one IP address plus browser. Users
behind a shared IP are undercounted, and one person on two devices counts twice.
In-app behaviour (features used, exports) needs the event pipeline, not these
logs.

## What is and is not logged

Logged: time, path, method, status, bytes, timings, country, referrer, user agent,
edge location, cache result and the viewer IP. Never logged: cookies (the
`axoview_refresh` sign-in cookie), query strings (the sign-in callback's one-time
code) and `X-Forwarded-For`. The Axoview privacy page should say that access logs
with IP addresses are kept for 90 days (`traffic_log_retention_days`).

## Cost and teardown

Parquet conversion adds a small per-GB charge for vended logs (see CloudWatch pricing),
and Athena $5 per TB scanned, so a small site pays cents a month. The bucket and
workgroup are `force_destroy`, and the log delivery is a plain AWS resource in
us-east-1, so environment destroys are unaffected. History goes with the
environment.

## First-party opt-in product analytics

This is separate from CloudFront access logs. After the deployer explicitly sets
`DEV_PRODUCT_ANALYTICS=on` or `PROD_PRODUCT_ANALYTICS=on` and applies the
infrastructure, signed-in users are offered a per-browser consent choice.
The default operator switch is off in dev and prod. Do Not Track is respected.
Users may revisit their choice at `/app?analytics=settings`.

Browser -> POST /api/analytics/events -> authenticated Express API ->
gzipped NDJSON batches in the private data bucket -> Glue `product_events` ->
existing Athena workgroup, saved `product-*` queries.

Allowed events: editor_session_started, diagram_opened, ai_message_sent,
agent_proposal_approved. No personal account identifier, IP, diagram ID,
diagram text, prompts, or arbitrary payload fields are collected. A random
in-memory session UUID supports *session*, not *unique user*, analytics.

Only `s3:PutObject` on `analytics/events/*` is added to the API role.
Event objects expire after 90 days; older object versions after 1 day.
Lifecycle deletion is asynchronous. Events are best-effort and may be lost.
Do not infer accurate conversion funnels, DAU or retention until a separate
privacy-reviewed analytics identity design exists. At higher volume migrate
to a buffered Firehose/Parquet stream to reduce S3 small-object overhead.
