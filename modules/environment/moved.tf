# State moves for the split of this module into modules/<function> (one block
# per resource, all instances move with it). Plans after the move show
# "has moved to" and no change; apply records the new addresses. Keep these
# until every environment's state has been applied once with them, then they
# can go (removing one early would plan that resource for destroy and create).

# --- network -----------------------------------------------------------------
moved {
  from = aws_vpc.this
  to   = module.network.aws_vpc.this
}

moved {
  from = aws_internet_gateway.this
  to   = module.network.aws_internet_gateway.this
}

moved {
  from = aws_subnet.public
  to   = module.network.aws_subnet.public
}

moved {
  from = aws_subnet.private
  to   = module.network.aws_subnet.private
}

moved {
  from = aws_route_table.public
  to   = module.network.aws_route_table.public
}

moved {
  from = aws_route_table_association.public
  to   = module.network.aws_route_table_association.public
}

moved {
  from = aws_eip.nat
  to   = module.network.aws_eip.nat
}

moved {
  from = aws_nat_gateway.this
  to   = module.network.aws_nat_gateway.this
}

moved {
  from = aws_route_table.private
  to   = module.network.aws_route_table.private
}

moved {
  from = aws_route_table_association.private
  to   = module.network.aws_route_table_association.private
}

moved {
  from = aws_vpc_endpoint.s3
  to   = module.network.aws_vpc_endpoint.s3
}

moved {
  from = aws_vpc_endpoint.dynamodb
  to   = module.network.aws_vpc_endpoint.dynamodb
}

# --- cluster -----------------------------------------------------------------
moved {
  from = aws_iam_role.eks_cluster
  to   = module.cluster.aws_iam_role.eks_cluster
}

moved {
  from = aws_iam_role_policy_attachment.eks_cluster
  to   = module.cluster.aws_iam_role_policy_attachment.eks_cluster
}

moved {
  from = aws_iam_role.eks_nodes
  to   = module.cluster.aws_iam_role.eks_nodes
}

moved {
  from = aws_iam_role_policy_attachment.eks_nodes_worker
  to   = module.cluster.aws_iam_role_policy_attachment.eks_nodes_worker
}

moved {
  from = aws_iam_role_policy_attachment.eks_nodes_ecr
  to   = module.cluster.aws_iam_role_policy_attachment.eks_nodes_ecr
}

moved {
  from = aws_iam_role_policy_attachment.eks_nodes_cni
  to   = module.cluster.aws_iam_role_policy_attachment.eks_nodes_cni
}

moved {
  from = aws_launch_template.nodes
  to   = module.cluster.aws_launch_template.nodes
}

moved {
  from = aws_eks_cluster.this
  to   = module.cluster.aws_eks_cluster.this
}

moved {
  from = aws_eks_access_entry.deployment
  to   = module.cluster.aws_eks_access_entry.deployment
}

moved {
  from = aws_eks_access_policy_association.deployment_admin
  to   = module.cluster.aws_eks_access_policy_association.deployment_admin
}

moved {
  from = aws_eks_node_group.this
  to   = module.cluster.aws_eks_node_group.this
}

moved {
  from = aws_eks_addon.pod_identity
  to   = module.cluster.aws_eks_addon.pod_identity
}

moved {
  from = aws_eks_addon.metrics_server
  to   = module.cluster.aws_eks_addon.metrics_server
}

moved {
  from = aws_iam_role.cloudwatch_observability
  to   = module.cluster.aws_iam_role.cloudwatch_observability
}

moved {
  from = aws_iam_role_policy_attachment.cloudwatch_agent
  to   = module.cluster.aws_iam_role_policy_attachment.cloudwatch_agent
}

moved {
  from = aws_iam_role_policy_attachment.xray_write
  to   = module.cluster.aws_iam_role_policy_attachment.xray_write
}

moved {
  from = aws_eks_addon.cloudwatch_observability
  to   = module.cluster.aws_eks_addon.cloudwatch_observability
}

moved {
  from = aws_cloudwatch_log_group.container_insights
  to   = module.cluster.aws_cloudwatch_log_group.container_insights
}

# --- data --------------------------------------------------------------------
moved {
  from = aws_s3_bucket.frontend
  to   = module.data.aws_s3_bucket.frontend
}

moved {
  from = aws_s3_bucket_public_access_block.frontend
  to   = module.data.aws_s3_bucket_public_access_block.frontend
}

moved {
  from = aws_s3_bucket_versioning.frontend
  to   = module.data.aws_s3_bucket_versioning.frontend
}

moved {
  from = aws_s3_bucket_server_side_encryption_configuration.frontend
  to   = module.data.aws_s3_bucket_server_side_encryption_configuration.frontend
}

moved {
  from = aws_s3_bucket.data
  to   = module.data.aws_s3_bucket.data
}

moved {
  from = aws_s3_bucket_public_access_block.data
  to   = module.data.aws_s3_bucket_public_access_block.data
}

moved {
  from = aws_s3_bucket_versioning.data
  to   = module.data.aws_s3_bucket_versioning.data
}

moved {
  from = aws_s3_bucket_server_side_encryption_configuration.data
  to   = module.data.aws_s3_bucket_server_side_encryption_configuration.data
}

moved {
  from = aws_dynamodb_table.app
  to   = module.data.aws_dynamodb_table.app
}

moved {
  from = aws_iam_role.app
  to   = module.data.aws_iam_role.app
}

moved {
  from = aws_iam_role_policy.app
  to   = module.data.aws_iam_role_policy.app
}

moved {
  from = aws_eks_pod_identity_association.app
  to   = module.data.aws_eks_pod_identity_association.app
}

# --- edge --------------------------------------------------------------------
moved {
  from = aws_ssm_parameter.canary
  to   = module.edge.aws_ssm_parameter.canary
}

moved {
  from = aws_wafv2_ip_set.viewer
  to   = module.edge.aws_wafv2_ip_set.viewer
}

moved {
  from = aws_wafv2_web_acl.viewer
  to   = module.edge.aws_wafv2_web_acl.viewer
}

moved {
  from = aws_security_group.alb
  to   = module.edge.aws_security_group.alb
}

moved {
  from = aws_security_group_rule.pods_from_alb
  to   = module.edge.aws_security_group_rule.pods_from_alb
}

moved {
  from = aws_lb.api
  to   = module.edge.aws_lb.api
}

moved {
  from = aws_lb_target_group.api_pods
  to   = module.edge.aws_lb_target_group.api_pods
}

moved {
  from = aws_lb_target_group.api_canary
  to   = module.edge.aws_lb_target_group.api_canary
}

moved {
  from = aws_acm_certificate.alb
  to   = module.edge.aws_acm_certificate.alb
}

moved {
  from = aws_route53_record.alb_cert_validation
  to   = module.edge.aws_route53_record.alb_cert_validation
}

moved {
  from = aws_acm_certificate_validation.alb
  to   = module.edge.aws_acm_certificate_validation.alb
}

moved {
  from = aws_route53_record.origin
  to   = module.edge.aws_route53_record.origin
}

moved {
  from = aws_lb_listener.https
  to   = module.edge.aws_lb_listener.https
}

moved {
  from = aws_cloudfront_origin_access_control.frontend
  to   = module.edge.aws_cloudfront_origin_access_control.frontend
}

moved {
  from = aws_cloudfront_function.router
  to   = module.edge.aws_cloudfront_function.router
}

moved {
  from = aws_acm_certificate.viewer
  to   = module.edge.aws_acm_certificate.viewer
}

moved {
  from = aws_route53_record.viewer_cert_validation
  to   = module.edge.aws_route53_record.viewer_cert_validation
}

moved {
  from = aws_acm_certificate_validation.viewer
  to   = module.edge.aws_acm_certificate_validation.viewer
}

moved {
  from = aws_cloudfront_distribution.this
  to   = module.edge.aws_cloudfront_distribution.this
}

moved {
  from = aws_s3_bucket_policy.frontend
  to   = module.edge.aws_s3_bucket_policy.frontend
}

moved {
  from = aws_route53_record.app_a
  to   = module.edge.aws_route53_record.app_a
}

moved {
  from = aws_route53_record.app_aaaa
  to   = module.edge.aws_route53_record.app_aaaa
}

moved {
  from = aws_s3_bucket.traffic
  to   = module.edge.aws_s3_bucket.traffic
}

moved {
  from = aws_s3_bucket_public_access_block.traffic
  to   = module.edge.aws_s3_bucket_public_access_block.traffic
}

moved {
  from = aws_s3_bucket_server_side_encryption_configuration.traffic
  to   = module.edge.aws_s3_bucket_server_side_encryption_configuration.traffic
}

moved {
  from = aws_s3_bucket_lifecycle_configuration.traffic
  to   = module.edge.aws_s3_bucket_lifecycle_configuration.traffic
}

moved {
  from = aws_s3_bucket_policy.traffic
  to   = module.edge.aws_s3_bucket_policy.traffic
}

moved {
  from = aws_cloudwatch_log_delivery_source.traffic
  to   = module.edge.aws_cloudwatch_log_delivery_source.traffic
}

moved {
  from = aws_cloudwatch_log_delivery_destination.traffic
  to   = module.edge.aws_cloudwatch_log_delivery_destination.traffic
}

moved {
  from = aws_cloudwatch_log_delivery.traffic
  to   = module.edge.aws_cloudwatch_log_delivery.traffic
}

moved {
  from = aws_glue_catalog_database.traffic
  to   = module.edge.aws_glue_catalog_database.traffic
}

moved {
  from = aws_glue_catalog_table.cloudfront
  to   = module.edge.aws_glue_catalog_table.cloudfront
}

moved {
  from = aws_athena_workgroup.traffic
  to   = module.edge.aws_athena_workgroup.traffic
}

moved {
  from = aws_athena_named_query.traffic
  to   = module.edge.aws_athena_named_query.traffic
}

# --- gitops ------------------------------------------------------------------
moved {
  from = aws_iam_role.argocd_ecr
  to   = module.gitops.aws_iam_role.argocd_ecr
}

moved {
  from = aws_iam_role_policy.argocd_ecr
  to   = module.gitops.aws_iam_role_policy.argocd_ecr
}

moved {
  from = aws_eks_pod_identity_association.argocd_ecr
  to   = module.gitops.aws_eks_pod_identity_association.argocd_ecr
}

moved {
  from = aws_iam_role.image_updater
  to   = module.gitops.aws_iam_role.image_updater
}

moved {
  from = aws_iam_role_policy.image_updater
  to   = module.gitops.aws_iam_role_policy.image_updater
}

moved {
  from = aws_eks_pod_identity_association.image_updater
  to   = module.gitops.aws_eks_pod_identity_association.image_updater
}

moved {
  from = aws_iam_role.frontend_publisher
  to   = module.gitops.aws_iam_role.frontend_publisher
}

moved {
  from = aws_iam_role_policy.frontend_publisher
  to   = module.gitops.aws_iam_role_policy.frontend_publisher
}

moved {
  from = aws_eks_pod_identity_association.frontend_publisher
  to   = module.gitops.aws_eks_pod_identity_association.frontend_publisher
}

moved {
  from = aws_iam_role.lb_controller
  to   = module.gitops.aws_iam_role.lb_controller
}

moved {
  from = aws_iam_role_policy.lb_controller
  to   = module.gitops.aws_iam_role_policy.lb_controller
}

moved {
  from = aws_eks_pod_identity_association.lb_controller
  to   = module.gitops.aws_eks_pod_identity_association.lb_controller
}

# --- identity ----------------------------------------------------------------
moved {
  from = aws_cognito_user_pool.this
  to   = module.identity.aws_cognito_user_pool.this
}

moved {
  from = aws_cognito_user_pool_client.spa
  to   = module.identity.aws_cognito_user_pool_client.spa
}

moved {
  from = aws_cognito_user_pool_client.mobile
  to   = module.identity.aws_cognito_user_pool_client.mobile
}

moved {
  from = aws_cognito_user_pool_domain.this
  to   = module.identity.aws_cognito_user_pool_domain.this
}

moved {
  from = aws_cognito_identity_provider.google
  to   = module.identity.aws_cognito_identity_provider.google
}

moved {
  from = aws_iam_role.cognito_pre_signup
  to   = module.identity.aws_iam_role.cognito_pre_signup
}

moved {
  from = aws_iam_role_policy.cognito_pre_signup
  to   = module.identity.aws_iam_role_policy.cognito_pre_signup
}

moved {
  from = aws_cloudwatch_log_group.cognito_pre_signup
  to   = module.identity.aws_cloudwatch_log_group.cognito_pre_signup
}

moved {
  from = aws_lambda_function.cognito_pre_signup
  to   = module.identity.aws_lambda_function.cognito_pre_signup
}

moved {
  from = aws_lambda_permission.cognito_pre_signup
  to   = module.identity.aws_lambda_permission.cognito_pre_signup
}

# --- ai ----------------------------------------------------------------------
moved {
  from = aws_bedrock_guardrail.ai
  to   = module.ai.aws_bedrock_guardrail.ai
}

moved {
  from = aws_bedrock_guardrail_version.ai
  to   = module.ai.aws_bedrock_guardrail_version.ai
}

moved {
  from = aws_iam_role_policy.app_ai
  to   = module.ai.aws_iam_role_policy.app_ai
}

moved {
  from = aws_s3vectors_vector_bucket.docs
  to   = module.ai.aws_s3vectors_vector_bucket.docs
}

moved {
  from = aws_s3vectors_index.manual
  to   = module.ai.aws_s3vectors_index.manual
}

moved {
  from = aws_iam_role_policy.app_docs_search
  to   = module.ai.aws_iam_role_policy.app_docs_search
}

moved {
  from = aws_iam_role.docs_indexer
  to   = module.ai.aws_iam_role.docs_indexer
}

moved {
  from = aws_iam_role_policy.docs_indexer
  to   = module.ai.aws_iam_role_policy.docs_indexer
}

moved {
  from = aws_eks_pod_identity_association.docs_indexer
  to   = module.ai.aws_eks_pod_identity_association.docs_indexer
}

# --- observability -----------------------------------------------------------
moved {
  from = aws_sns_topic.alerts
  to   = module.observability.aws_sns_topic.alerts
}

moved {
  from = aws_sns_topic_subscription.alerts_email
  to   = module.observability.aws_sns_topic_subscription.alerts_email
}

moved {
  from = aws_cloudwatch_metric_alarm.api_down
  to   = module.observability.aws_cloudwatch_metric_alarm.api_down
}

moved {
  from = aws_cloudwatch_metric_alarm.api_degraded
  to   = module.observability.aws_cloudwatch_metric_alarm.api_degraded
}

moved {
  from = aws_cloudwatch_metric_alarm.api_zone
  to   = module.observability.aws_cloudwatch_metric_alarm.api_zone
}

moved {
  from = aws_cloudwatch_metric_alarm.api_5xx_rate
  to   = module.observability.aws_cloudwatch_metric_alarm.api_5xx_rate
}

moved {
  from = aws_cloudwatch_metric_alarm.api_latency
  to   = module.observability.aws_cloudwatch_metric_alarm.api_latency
}

moved {
  from = aws_cloudwatch_metric_alarm.nodes_below_minimum
  to   = module.observability.aws_cloudwatch_metric_alarm.nodes_below_minimum
}

moved {
  from = aws_cloudwatch_metric_alarm.nodes_failed
  to   = module.observability.aws_cloudwatch_metric_alarm.nodes_failed
}

moved {
  from = aws_cloudwatch_metric_alarm.nat_errors
  to   = module.observability.aws_cloudwatch_metric_alarm.nat_errors
}

moved {
  from = aws_cloudwatch_metric_alarm.api_containers
  to   = module.observability.aws_cloudwatch_metric_alarm.api_containers
}

moved {
  from = aws_cloudwatch_metric_alarm.deploy_hooks
  to   = module.observability.aws_cloudwatch_metric_alarm.deploy_hooks
}

moved {
  from = aws_cloudwatch_metric_alarm.ai_errors
  to   = module.observability.aws_cloudwatch_metric_alarm.ai_errors
}

moved {
  from = aws_cloudwatch_metric_alarm.docs_index_failed
  to   = module.observability.aws_cloudwatch_metric_alarm.docs_index_failed
}

moved {
  from = aws_cloudwatch_metric_alarm.ai_blocked_spike
  to   = module.observability.aws_cloudwatch_metric_alarm.ai_blocked_spike
}

moved {
  from = aws_cloudwatch_metric_alarm.canary_errors
  to   = module.observability.aws_cloudwatch_metric_alarm.canary_errors
}

moved {
  from = aws_cloudwatch_metric_alarm.canary_latency
  to   = module.observability.aws_cloudwatch_metric_alarm.canary_latency
}

moved {
  from = aws_cloudwatch_metric_alarm.canary_unhealthy
  to   = module.observability.aws_cloudwatch_metric_alarm.canary_unhealthy
}

moved {
  from = aws_iam_role.canary_abort
  to   = module.observability.aws_iam_role.canary_abort
}

moved {
  from = aws_iam_role_policy.canary_abort
  to   = module.observability.aws_iam_role_policy.canary_abort
}

moved {
  from = aws_cloudwatch_log_group.canary_abort
  to   = module.observability.aws_cloudwatch_log_group.canary_abort
}

moved {
  from = aws_lambda_function.canary_abort
  to   = module.observability.aws_lambda_function.canary_abort
}

moved {
  from = aws_lambda_permission.canary_abort
  to   = module.observability.aws_lambda_permission.canary_abort
}

moved {
  from = aws_cloudwatch_dashboard.observability
  to   = module.observability.aws_cloudwatch_dashboard.observability
}

moved {
  from = aws_cloudwatch_log_metric_filter.docs
  to   = module.observability.aws_cloudwatch_log_metric_filter.docs
}

moved {
  from = aws_cloudwatch_log_metric_filter.ai
  to   = module.observability.aws_cloudwatch_log_metric_filter.ai
}

moved {
  from = aws_route53_health_check.site
  to   = module.observability.aws_route53_health_check.site
}

moved {
  from = aws_sns_topic.alerts_us_east_1
  to   = module.observability.aws_sns_topic.alerts_us_east_1
}

moved {
  from = aws_sns_topic_subscription.alerts_us_east_1_email
  to   = module.observability.aws_sns_topic_subscription.alerts_us_east_1_email
}

moved {
  from = aws_cloudwatch_metric_alarm.site
  to   = module.observability.aws_cloudwatch_metric_alarm.site
}

# --- cost --------------------------------------------------------------------
moved {
  from = aws_budgets_budget.account
  to   = module.cost.aws_budgets_budget.account
}

moved {
  from = aws_budgets_budget.bedrock
  to   = module.cost.aws_budgets_budget.bedrock
}

moved {
  from = aws_ce_anomaly_monitor.services
  to   = module.cost.aws_ce_anomaly_monitor.services
}

moved {
  from = aws_ce_anomaly_subscription.daily
  to   = module.cost.aws_ce_anomaly_subscription.daily
}
