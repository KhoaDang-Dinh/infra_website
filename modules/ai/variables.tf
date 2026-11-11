variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
}

variable "aws_region" {
  type = string
}

variable "ai_nova_enabled" {
  description = "Axoview AI chat with Amazon Bedrock Nova (ai.tf): a guardrail, the API's Bedrock grant and its model settings. Off by default; the app keeps its mock preview until this is on."
  type        = bool
  default     = false
}

variable "ai_model_id" {
  description = "Nova text model for AI chat: amazon.nova-{micro,lite,pro}-v1:0 or its cross-region inference profile. ap-southeast-1 has no in-region Nova Lite, so the default is the APAC profile."
  type        = string
  default     = "apac.amazon.nova-lite-v1:0"

  validation {
    condition     = can(regex("^(?:(?:us|eu|apac|ca|jp|au)\\.)?amazon\\.nova-(?:micro|lite|pro)-v1:0$", var.ai_model_id))
    error_message = "ai_model_id must be an Amazon Nova text model (amazon.nova-lite-v1:0) or its inference profile (apac.amazon.nova-lite-v1:0); the API accepts only these."
  }
}

variable "ai_model_routing_enabled" {
  description = "Model routing for the assistant (Axoview ADR 0061): also grant ai_strong_model_id and publish it, so the API sends harder messages to it. Needs ai_nova_enabled. Off by default."
  type        = bool
  default     = false
}

variable "ai_strong_model_id" {
  description = "The stronger Nova text model for model routing, called the same way as ai_model_id. Used only when ai_model_routing_enabled is on."
  type        = string
  default     = "apac.amazon.nova-pro-v1:0"

  validation {
    condition     = can(regex("^(?:(?:us|eu|apac|ca|jp|au)\\.)?amazon\\.nova-(?:micro|lite|pro)-v1:0$", var.ai_strong_model_id))
    error_message = "ai_strong_model_id must be an Amazon Nova text model (amazon.nova-pro-v1:0) or its inference profile (apac.amazon.nova-pro-v1:0); the API accepts only these."
  }
}

variable "ai_docs_search_enabled" {
  description = "Public docs search (docs_search.tf): an S3 Vectors index of the Axoview user manual, the docs-index Job's role and the API's query grant. Off by default; the API then searches the manual by keyword only."
  type        = bool
  default     = false
}

variable "ai_embed_model_id" {
  description = "Embedding model for docs search. Cohere Embed v3 (1024 dimensions, the index's size); multilingual by default so questions in the app's other languages match the English manual. Titan Text Embeddings V2 is not offered in ap-southeast-1."
  type        = string
  default     = "cohere.embed-multilingual-v3"

  validation {
    condition     = contains(["cohere.embed-multilingual-v3", "cohere.embed-english-v3"], var.ai_embed_model_id)
    error_message = "ai_embed_model_id must be cohere.embed-multilingual-v3 or cohere.embed-english-v3 (1024-dimension models the index is built for)."
  }
}

variable "app_role_name" {
  description = "The API pods' IAM role (data module); AI grants attach to it."
  type        = string
}

variable "pod_identity_cluster_name" {
  description = "EKS cluster name, available once the Pod Identity agent runs (associations wait for it)."
  type        = string
}
