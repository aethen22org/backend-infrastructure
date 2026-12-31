variable "account_id" {
  description = "Cloudflare account supplied via TF_VAR_account_id."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.account_id))
    error_message = "Supply the Cloudflare account ID as 32 lowercase hexadecimal characters."
  }
}

variable "bucket_name" {
  description = "Name of the new private Standard bucket."
  type        = string
  default     = "backend-infrastructure"
  nullable    = false

  validation {
    condition     = length(var.bucket_name) >= 3 && length(var.bucket_name) <= 64 && can(regex("^[a-z0-9][a-z0-9-]*[a-z0-9]$", var.bucket_name))
    error_message = "Use 3–64 lowercase letters, digits or interior hyphens."
  }
}
