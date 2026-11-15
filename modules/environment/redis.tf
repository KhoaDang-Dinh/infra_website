# Redis is disposable acceleration. Durable collaboration updates live in
# DynamoDB and compacted diagrams in S3, both regional multi-AZ services.
resource "random_password" "redis" {
  length  = 40
  special = false
}

resource "aws_elasticache_subnet_group" "collaboration" {
  name       = "${local.name}-collaboration"
  subnet_ids = module.network.private_subnet_ids
}

resource "aws_security_group" "redis" {
  name_prefix = "${local.name}-redis-"
  description = "TLS Redis from EKS nodes only"
  vpc_id      = module.network.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "redis_from_eks" {
  security_group_id            = aws_security_group.redis.id
  referenced_security_group_id = module.cluster.cluster_security_group_id
  from_port                    = 6379
  to_port                      = 6379
  ip_protocol                  = "tcp"
}

resource "aws_elasticache_replication_group" "collaboration" {
  replication_group_id        = "${local.name}-collaboration"
  description                 = "Axoview realtime cache and PubSub"
  engine                      = "redis"
  engine_version              = "7.1"
  node_type                   = "cache.t4g.small"
  num_cache_clusters          = var.environment == "prod" ? 2 : 1
  automatic_failover_enabled  = var.environment == "prod"
  multi_az_enabled            = var.environment == "prod"
  preferred_cache_cluster_azs = var.environment == "prod" ? module.network.azs : [module.network.azs[0]]
  subnet_group_name           = aws_elasticache_subnet_group.collaboration.name
  security_group_ids          = [aws_security_group.redis.id]
  transit_encryption_enabled  = true
  at_rest_encryption_enabled  = true
  auth_token                  = random_password.redis.result
  auth_token_update_strategy  = "ROTATE"
  port                        = 6379
  snapshot_retention_limit    = 0
  auto_minor_version_upgrade  = true
}

resource "aws_ssm_parameter" "redis_url" {
  name  = "/${var.project_name}/${var.environment}/deployment/redis_url"
  type  = "SecureString"
  value = "rediss://:${random_password.redis.result}@${aws_elasticache_replication_group.collaboration.primary_endpoint_address}:6379"
}
