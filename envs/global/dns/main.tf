# The apex hosted zone for root_domain.
#
# If the domain already has a public hosted zone that Terraform did not create,
# Apply infrastructure passes its ID as existing_zone_id and this stack only
# references it; it never creates a second zone and never deletes yours.
# Otherwise this stack creates the zone and protects it with prevent_destroy.
#
# Either way the zone ID is published to SSM, and the environment stacks look
# the zone up by that ID, not by name, so duplicate zones can't make them
# ambiguous.

resource "aws_route53_zone" "this" {
  count = var.existing_zone_id == null ? 1 : 0

  name = var.root_domain

  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Name = var.root_domain
  }
}

# Earlier versions declared a single, unindexed zone.
moved {
  from = aws_route53_zone.this
  to   = aws_route53_zone.this[0]
}

data "aws_route53_zone" "existing" {
  count = var.existing_zone_id == null ? 0 : 1

  zone_id = var.existing_zone_id

  lifecycle {
    postcondition {
      condition     = trimsuffix(self.name, ".") == var.root_domain && !self.private_zone
      error_message = "existing_zone_id ${var.existing_zone_id} is not the public hosted zone for ${var.root_domain}."
    }
  }
}

locals {
  zone_id      = var.existing_zone_id == null ? aws_route53_zone.this[0].zone_id : data.aws_route53_zone.existing[0].zone_id
  name_servers = var.existing_zone_id == null ? aws_route53_zone.this[0].name_servers : data.aws_route53_zone.existing[0].name_servers
}

# Contract for envs/dev and envs/prod.
resource "aws_ssm_parameter" "route53_zone_id" {
  name  = "/axoview/global/route53_zone_id"
  type  = "String"
  value = local.zone_id

  tags = {
    Contract = "global"
  }
}
