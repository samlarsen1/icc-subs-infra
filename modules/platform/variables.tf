variable "account_id" {
  description = "Cloudflare account ID. Supplied at plan time, never committed."
  type        = string
  sensitive   = true
}

variable "environment" {
  description = "Environment name: staging or production."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "The environment must be staging or production."
  }
}
