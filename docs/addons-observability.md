# EKS add-ons and observability

## Required runtime add-ons

The managed-node-group design requires:

1. AWS Load Balancer Controller for ALB-backed Ingress.
2. Metrics Server for HPA CPU metrics.
3. ExternalDNS if Kubernetes should create the Route 53 origin records.
4. EKS Pod Identity Agent, already enabled by the platform Terraform module.

Metrics Server and ExternalDNS are available as EKS community add-ons. AWS Load Balancer Controller remains installed separately with Helm for this non-Auto-Mode cluster.

The controller IAM roles/policies should be environment-scoped and use EKS Pod Identity rather than node IAM credentials.

## Observability target

Use one observability namespace per cluster:

```text
namespace: observability

OpenTelemetry Collector
Grafana
Loki
Tempo
Mimir/Prometheus
```

Recommended topology:

```text
Axoview API
   |
   | OTLP
   v
OTel Collector gateway
   |       |       |
   v       v       v
 Loki    Mimir   Tempo
      \    |    /
         Grafana
```

Start with infrastructure telemetry before application instrumentation:

- EKS node/pod CPU and memory
- pod restarts
- ALB request count, latency, 4xx/5xx
- Kubernetes events
- backend stdout/stderr

Then add application OpenTelemetry in the Axoview repository:

- HTTP server spans
- AWS SDK S3/DynamoDB spans
- trace IDs in structured logs
- request duration/error metrics

Do not use user IDs, email addresses, diagram IDs, or workspace IDs as Prometheus label values.

## Cost note

For dev, keep observability minimal and allow the dev cluster to be destroyed when not in use. Production observability should retain enough history to support SLO/error-budget analysis.

LGTM deployment manifests/charts are intentionally separate from the Axoview workload so the application can emit standard OTLP regardless of the chosen telemetry backend.
