variable "name" {
  description = "Resource name prefix: <project>-<environment>."
  type        = string
}

variable "project_name" {
  type    = string
  default = "axoview"
}

variable "domain_name" {
  description = "Public application hostname for this environment."
  type        = string
}

variable "mobile_app_scheme" {
  description = "Custom URL scheme of the mobile app (e.g. axoview). Creates a Cognito app client for it, returning to <scheme>://auth/callback. Empty: no mobile client."
  type        = string
  default     = ""

  validation {
    condition     = var.mobile_app_scheme == "" || (can(regex("^[a-z][a-z0-9+.-]{1,31}$", var.mobile_app_scheme)) && !contains(["http", "https", "javascript", "data", "file"], var.mobile_app_scheme))
    error_message = "mobile_app_scheme must be a lower-case URL scheme such as axoview, and not http(s), javascript, data or file."
  }
}

variable "app_role_name" {
  description = "The API pods' IAM role (data module): it may look accounts up in this pool, for sharing by email."
  type        = string
}
