# --- Axoview AI chat (Phase 2: Bedrock Nova, axoview docs/ai/phase2.md) -------
# Opt-in per environment (ai_nova_enabled, default off). When on: a Bedrock
# guardrail the API applies to every input, retrieved passage and answer, an
# IAM grant limited to that guardrail and the configured Nova model (plus the
# strong model when model routing is on), and
# the IDs the API needs (SSM -> argocd-bootstrap.sh -> axoview-runtime-config).
# The API only answers with the model when all of them are present (otherwise
# it keeps its mock preview), and its daily request caps bound the spend.

locals {
  ai_enabled = var.ai_nova_enabled
  # apac.amazon.nova-lite-v1:0 -> amazon.nova-lite-v1:0 (the foundation model a
  # cross-region inference profile routes to).
  ai_model_base       = replace(var.ai_model_id, "/^(us|eu|apac|ca|jp|au)\\./", "")
  ai_model_is_profile = local.ai_model_base != var.ai_model_id
  ai_profile_arn      = "arn:${data.aws_partition.current.partition}:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/${var.ai_model_id}"

  # Model routing (Axoview ADR 0061): the API may also call a stronger Nova
  # model for harder messages. Granted the same way as the configured model.
  ai_routing            = local.ai_enabled && var.ai_model_routing_enabled
  ai_strong_base        = replace(var.ai_strong_model_id, "/^(us|eu|apac|ca|jp|au)\\./", "")
  ai_strong_is_profile  = local.ai_strong_base != var.ai_strong_model_id
  ai_strong_profile_arn = "arn:${data.aws_partition.current.partition}:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/${var.ai_strong_model_id}"
}

resource "aws_bedrock_guardrail" "ai" {
  count = local.ai_enabled ? 1 : 0

  name                      = "${var.name}-ai"
  description               = "Axoview AI chat: content filters and prompt-attack detection, applied by the API to input, retrieved text and output."
  blocked_input_messaging   = "This request cannot be processed under the Axoview AI safety policy."
  blocked_outputs_messaging = "The answer was withheld under the Axoview AI safety policy."

  content_policy_config {
    dynamic "filters_config" {
      for_each = ["SEXUAL", "VIOLENCE", "HATE", "INSULTS", "MISCONDUCT"]
      content {
        type            = filters_config.value
        input_strength  = "HIGH"
        output_strength = "HIGH"
      }
    }
    # Prompt attacks are an input-side check (output strength must be NONE).
    filters_config {
      type            = "PROMPT_ATTACK"
      input_strength  = "HIGH"
      output_strength = "NONE"
    }
  }
}

# The API pins a published version, never DRAFT. A guardrail change publishes
# a new version (and the next bootstrap restarts the API with it); old
# versions are kept so pods still using one keep working until then.
resource "aws_bedrock_guardrail_version" "ai" {
  count = local.ai_enabled ? 1 : 0

  guardrail_arn = aws_bedrock_guardrail.ai[0].guardrail_arn
  description   = "Published by Terraform for the Axoview API."
  skip_destroy  = true

  lifecycle {
    replace_triggered_by = [aws_bedrock_guardrail.ai[0]]
  }
}

resource "aws_iam_role_policy" "app_ai" {
  count = local.ai_enabled ? 1 : 0

  name = "${var.name}-app-ai"
  role = var.app_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    # for ... if keeps statements whose shapes differ in one list (a
    # conditional would need both branches to have the same type).
    Statement = concat(
      [for statement in [
        {
          Sid      = "InvokeNovaProfile"
          Effect   = "Allow"
          Action   = ["bedrock:InvokeModel"]
          Resource = local.ai_profile_arn
        },
        {
          # The profile routes each request to the model in one of its
          # destination regions; allow that model only through this profile.
          Sid      = "InvokeNovaThroughProfile"
          Effect   = "Allow"
          Action   = ["bedrock:InvokeModel"]
          Resource = "arn:${data.aws_partition.current.partition}:bedrock:*::foundation-model/${local.ai_model_base}"
          Condition = {
            StringEquals = { "bedrock:InferenceProfileArn" = local.ai_profile_arn }
          }
        },
      ] : statement if local.ai_model_is_profile],
      [for statement in [
        {
          Sid      = "InvokeNova"
          Effect   = "Allow"
          Action   = ["bedrock:InvokeModel"]
          Resource = "arn:${data.aws_partition.current.partition}:bedrock:${var.aws_region}::foundation-model/${var.ai_model_id}"
        },
      ] : statement if !local.ai_model_is_profile],
      [for statement in [
        {
          Sid      = "InvokeStrongNovaProfile"
          Effect   = "Allow"
          Action   = ["bedrock:InvokeModel"]
          Resource = local.ai_strong_profile_arn
        },
        {
          Sid      = "InvokeStrongNovaThroughProfile"
          Effect   = "Allow"
          Action   = ["bedrock:InvokeModel"]
          Resource = "arn:${data.aws_partition.current.partition}:bedrock:*::foundation-model/${local.ai_strong_base}"
          Condition = {
            StringEquals = { "bedrock:InferenceProfileArn" = local.ai_strong_profile_arn }
          }
        },
      ] : statement if local.ai_routing && local.ai_strong_is_profile],
      [for statement in [
        {
          Sid      = "InvokeStrongNova"
          Effect   = "Allow"
          Action   = ["bedrock:InvokeModel"]
          Resource = "arn:${data.aws_partition.current.partition}:bedrock:${var.aws_region}::foundation-model/${var.ai_strong_model_id}"
        },
      ] : statement if local.ai_routing && !local.ai_strong_is_profile],
      [
        {
          Sid      = "ApplyGuardrail"
          Effect   = "Allow"
          Action   = ["bedrock:ApplyGuardrail"]
          Resource = [aws_bedrock_guardrail.ai[0].guardrail_arn, "${aws_bedrock_guardrail.ai[0].guardrail_arn}:*"]
        },
      ]
    )
  })
}
