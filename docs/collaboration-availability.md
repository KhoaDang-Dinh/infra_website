# Collaboration availability

Production retains the existing two-AZ ALB, API topology spread, disruption
budget, per-AZ NAT gateways, and regional S3/DynamoDB storage. This change adds:

- A TLS/authenticated ElastiCache Redis primary and replica in different AZs,
  with automatic failover. Dev has one cache node.
- Two additional production on-demand EKS nodes, one anchored in each AZ. The
  existing general group is preserved to avoid replacing live nodes in rollout.
- Four minimum production API pods and a 50% HPA utilization target, with higher
  per-pod limits for temporary survivor load. Existing zone spreading distributes
  the replicas. Capacity must still be load-tested against actual traffic.
- SSM SecureString to Kubernetes Secret delivery of REDIS_URL. Secret changes
  trigger the existing controlled rollout. Redis credentials are never written
  into the runtime ConfigMap or deployment manifests.
- No table change: expired cursor/deduplication records use the table's existing
  `expiresAt` TTL. Journal records without TTL are removed only after the
  application has committed their checkpoint.

These resources increase idle cost: production adds two EKS worker nodes and two
Redis cache nodes; dev adds one Redis node. No resources are provisioned merely
by preparing these changes.

## Rollout and outage drill

Apply to dev, deploy matching application/backend images, and verify live changes
between two browsers. Block WebRTC in one browser and repeat using SSE alone.
Restart an API pod before its JSON checkpoint and verify that acknowledged edits
reappear from the durable journal. Restart/fail over Redis while editing: clients
must continue through the durable polling/replay path.

Before production, review `terraform plan`, confirm warm pods and nodes in both
AZs, and load-test the remaining capacity with one zone unavailable. In a planned
outage drill, verify ALB health removal, reconnecting SSE streams, Redis primary
failover, access to S3/DynamoDB/Cognito and container registries through the
surviving zone, and convergence after disconnected clients reconnect.

The design allows interruption and retry during failover; it does not promise
zero latency or unlimited load in the surviving zone. Redis is not the durable
copy of diagram edits. Local tests cannot establish a live AWS recovery time.
