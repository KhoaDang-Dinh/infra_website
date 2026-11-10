# Viewer access control (var.viewer_access_control). The web ACL exists for both
# ON and OFF and stays attached to the distribution; the mode only switches its
# default action. Deleting a web ACL right after detaching it from CloudFront
# fails with WAFAssociatedItemException (AWS keeps the association for minutes
# after the distribution deploys), so an ON/OFF switch must never delete it.
locals {
  viewer_waf = var.viewer_access_control != "NONE"
}

resource "aws_wafv2_ip_set" "viewer" {
  count    = local.viewer_waf ? 1 : 0
  provider = aws.us_east_1

  name               = "${var.name}-viewers"
  scope              = "CLOUDFRONT"
  ip_address_version = "IPV4"
  addresses          = var.viewer_allowed_ipv4_cidrs
}

resource "aws_wafv2_web_acl" "viewer" {
  count    = local.viewer_waf ? 1 : 0
  provider = aws.us_east_1

  name  = "${var.name}-viewer-access"
  scope = "CLOUDFRONT"

  # ON: block everyone the allowlist rule below does not let in. OFF: allow all.
  default_action {
    dynamic "block" {
      for_each = var.viewer_access_control == "ON" ? [1] : []
      content {}
    }
    dynamic "allow" {
      for_each = var.viewer_access_control == "ON" ? [] : [1]
      content {}
    }
  }

  rule {
    name     = "allow-approved-ipv4"
    priority = 1

    action {
      allow {}
    }

    statement {
      ip_set_reference_statement {
        arn = aws_wafv2_ip_set.viewer[0].arn
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-allow-approved-ipv4"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${var.name}-viewer-access"
    sampled_requests_enabled   = true
  }
}

resource "aws_security_group" "alb" {
  name        = "${var.name}-alb"
  description = "CloudFront-facing Axoview ALB"
  vpc_id      = var.vpc_id

  ingress {
    description     = "HTTPS from CloudFront origin-facing network"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    prefix_list_ids = [data.aws_ec2_managed_prefix_list.cloudfront_origin.id]
  }

  egress {
    description     = "API pods (IP targets, container port)"
    from_port       = 3001
    to_port         = 3001
    protocol        = "tcp"
    security_groups = [var.cluster_security_group_id]
  }
}

# Pods use the node ENIs' security group (VPC CNI), so this rule lets the ALB
# reach every API pod directly.
resource "aws_security_group_rule" "pods_from_alb" {
  type                     = "ingress"
  security_group_id        = var.cluster_security_group_id
  source_security_group_id = aws_security_group.alb.id
  from_port                = 3001
  to_port                  = 3001
  protocol                 = "tcp"
  description              = "ALB to Axoview API pods"
}

resource "aws_lb" "api" {
  name               = substr("${var.name}-api", 0, 32)
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = var.public_subnet_ids

  drop_invalid_header_fields = true
  enable_deletion_protection = var.environment == "prod"
}

# The ALB sends each request to the API pod with the fewest requests in flight
# (least outstanding requests). That needs the pods themselves as targets
# (target_type ip): with node targets, kube-proxy would pick a pod at random
# behind the ALB's choice. The AWS Load Balancer Controller keeps the pod IPs
# registered through a TargetGroupBinding (argocd-bootstrap.sh); it may only
# register and deregister targets in this group (modules/gitops), never create load
# balancers or security groups.
resource "aws_lb_target_group" "api_pods" {
  name        = substr("${var.name}-api-pods", 0, 32)
  port        = 3001
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  load_balancing_algorithm_type = "least_outstanding_requests"
  # A terminating pod stops getting new requests at once; 30s lets requests
  # in flight finish (the default 300s would slow every rollout).
  deregistration_delay = 30

  health_check {
    enabled             = true
    path                = "/healthz"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 10
    timeout             = 5
    matcher             = "200"
  }
}

# Canary (docs/breaking-changes.md): the second group behind the listener. One
# API pod of a new version (the axoview-api-canary Deployment, created by the
# argocd job when api_canary_image is set, or always in follow-latest mode,
# canary_weight.tf) is registered here, and the listener sends it
# local.api_canary_weight percent of /api. At weight 0 it gets nothing,
# and an empty target group costs nothing.
resource "aws_lb_target_group" "api_canary" {
  name        = substr("${var.name}-api-canary", 0, 32)
  port        = 3001
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  load_balancing_algorithm_type = "least_outstanding_requests"
  deregistration_delay          = 30

  health_check {
    enabled             = true
    path                = "/healthz"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 10
    timeout             = 5
    matcher             = "200"
  }
}

resource "aws_acm_certificate" "alb" {
  domain_name       = "origin.${var.domain_name}"
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "alb_cert_validation" {
  for_each = {
    for option in aws_acm_certificate.alb.domain_validation_options :
    option.domain_name => {
      name   = option.resource_record_name
      record = option.resource_record_value
      type   = option.resource_record_type
    }
  }

  zone_id = var.route53_zone_id
  name    = each.value.name
  type    = each.value.type
  ttl     = 60
  records = [each.value.record]

  # ACM derives the validation CNAME from the domain and the account, so a
  # record left by an earlier certificate (a lost or older state) has exactly
  # this name and value. Overwrite adopts it instead of failing the apply.
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "alb" {
  certificate_arn         = aws_acm_certificate.alb.arn
  validation_record_fqdns = [for record in aws_route53_record.alb_cert_validation : record.fqdn]
}

resource "aws_route53_record" "origin" {
  zone_id = var.route53_zone_id
  name    = "origin.${var.domain_name}"
  type    = "A"

  alias {
    name                   = aws_lb.api.dns_name
    zone_id                = aws_lb.api.zone_id
    evaluate_target_health = false
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.api.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.alb.certificate_arn

  # Stable pods get 100 - local.api_canary_weight percent of /api, the canary
  # the rest (canary_weight.tf). Manual mode: the Apply infrastructure input, and a
  # plain apply resets it to 0. Follow-latest mode: the stored weight in SSM,
  # which a plain apply keeps and the abort Lambda sets to 0.
  default_action {
    type = "forward"

    forward {
      target_group {
        arn    = aws_lb_target_group.api_pods.arn
        weight = 100 - local.api_canary_weight
      }

      target_group {
        arn    = aws_lb_target_group.api_canary.arn
        weight = local.api_canary_weight
      }

      # While traffic is split, a viewer stays on the version it first got
      # (ALB cookie AWSALBTG, passed through CloudFront like every /api
      # cookie), so one session never alternates between versions.
      stickiness {
        enabled  = local.api_canary_weight > 0 && local.api_canary_weight < 100
        duration = 3600
      }
    }
  }
}

resource "aws_cloudfront_origin_access_control" "frontend" {
  name                              = "${var.name}-frontend"
  description                       = "Axoview private frontend S3 origin"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

data "aws_cloudfront_cache_policy" "optimized" {
  name = "Managed-CachingOptimized"
}

data "aws_cloudfront_cache_policy" "disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  name = "Managed-AllViewerExceptHostHeader"
}

resource "aws_cloudfront_function" "router" {
  name    = "${var.name}-router"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = file("${path.module}/frontend-router.js")
}

resource "aws_acm_certificate" "viewer" {
  provider          = aws.us_east_1
  domain_name       = var.domain_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "viewer_cert_validation" {
  for_each = {
    for option in aws_acm_certificate.viewer.domain_validation_options :
    option.domain_name => {
      name   = option.resource_record_name
      record = option.resource_record_value
      type   = option.resource_record_type
    }
  }

  zone_id = var.route53_zone_id
  name    = each.value.name
  type    = each.value.type
  ttl     = 60
  records = [each.value.record]

  # ACM derives the validation CNAME from the domain and the account, so a
  # record left by an earlier certificate (a lost or older state) has exactly
  # this name and value. Overwrite adopts it instead of failing the apply.
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "viewer" {
  provider                = aws.us_east_1
  certificate_arn         = aws_acm_certificate.viewer.arn
  validation_record_fqdns = [for record in aws_route53_record.viewer_cert_validation : record.fqdn]
}

locals {
  # The viewer allowlist is IPv4 only, and with access control ON the WAF blocks
  # everything it does not list, so an IPv6 viewer is always blocked even from
  # an allowed network ("Request blocked"). Browsers prefer IPv6 when they have
  # it, so while ON the distribution is IPv4 only (no IPv6, no AAAA record).
  viewer_ipv6 = var.viewer_access_control != "ON"
}

resource "aws_cloudfront_distribution" "this" {
  web_acl_id          = local.viewer_waf ? aws_wafv2_web_acl.viewer[0].arn : null
  enabled             = true
  is_ipv6_enabled     = local.viewer_ipv6
  comment             = var.name
  default_root_object = "index.html"
  aliases             = [var.domain_name]
  price_class         = "PriceClass_200"

  origin {
    domain_name              = var.frontend_bucket_regional_domain_name
    origin_id                = "frontend"
    origin_access_control_id = aws_cloudfront_origin_access_control.frontend.id
  }

  origin {
    domain_name = trimsuffix(aws_route53_record.origin.fqdn, ".")
    origin_id   = "api"

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id       = "frontend"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD", "OPTIONS"]
    cached_methods         = ["GET", "HEAD", "OPTIONS"]
    compress               = true
    cache_policy_id        = data.aws_cloudfront_cache_policy.optimized.id

    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.router.arn
    }
  }

  # Realtime sync stream (GET /api/sync/events, Server-Sent Events, in the
  # Axoview API). Listed before /api/* so it wins. Compression off: CloudFront
  # must pass each event through as it arrives, not buffer the stream to
  # compress it. The API pings every 15s, inside CloudFront's 30s origin read
  # timeout and the ALB's 60s idle timeout.
  ordered_cache_behavior {
    path_pattern             = "/api/sync/*"
    target_origin_id         = "api"
    viewer_protocol_policy   = "https-only"
    allowed_methods          = ["GET", "HEAD", "OPTIONS"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = false
    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  ordered_cache_behavior {
    path_pattern             = "/api/*"
    target_origin_id         = "api"
    viewer_protocol_policy   = "https-only"
    allowed_methods          = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
    cached_methods           = ["GET", "HEAD", "OPTIONS"]
    compress                 = true
    cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
  }

  # OAuth discovery for AI agents (Axoview ADR 0059): MCP clients look for the
  # authorization server and protected resource metadata at the RFC 8414 /
  # RFC 9728 well-known paths, which the API serves. Only these prefixes: the
  # rest of /.well-known stays the site's.
  dynamic "ordered_cache_behavior" {
    for_each = ["/.well-known/oauth-*", "/.well-known/openid-configuration/*"]
    content {
      path_pattern             = ordered_cache_behavior.value
      target_origin_id         = "api"
      viewer_protocol_policy   = "https-only"
      allowed_methods          = ["GET", "HEAD", "OPTIONS"]
      cached_methods           = ["GET", "HEAD"]
      compress                 = true
      cache_policy_id          = data.aws_cloudfront_cache_policy.disabled.id
      origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host.id
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.viewer.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

resource "aws_s3_bucket_policy" "frontend" {
  bucket = var.frontend_bucket_id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowCloudFrontReadOnly"
      Effect    = "Allow"
      Principal = { Service = "cloudfront.amazonaws.com" }
      Action    = "s3:GetObject"
      Resource  = "${var.frontend_bucket_arn}/*"
      Condition = {
        StringEquals = {
          "AWS:SourceArn" = aws_cloudfront_distribution.this.arn
        }
      }
    }]
  })
}

resource "aws_route53_record" "app_a" {
  zone_id = var.route53_zone_id
  name    = var.domain_name
  type    = "A"

  alias {
    name                   = aws_cloudfront_distribution.this.domain_name
    zone_id                = aws_cloudfront_distribution.this.hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "app_aaaa" {
  count = local.viewer_ipv6 ? 1 : 0

  zone_id = var.route53_zone_id
  name    = var.domain_name
  type    = "AAAA"

  alias {
    name                   = aws_cloudfront_distribution.this.domain_name
    zone_id                = aws_cloudfront_distribution.this.hosted_zone_id
    evaluate_target_health = false
  }
}

moved {
  from = aws_route53_record.app_aaaa
  to   = aws_route53_record.app_aaaa[0]
}
