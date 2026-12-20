terraform {
  required_version = ">= 1.9.0"

  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.0"
    }
  }

  # State backend is not chosen yet (see README). Until it is, do not apply from a laptop
  # and CI: state would diverge.
}

# The API token comes from the CLOUDFLARE_API_TOKEN environment variable.
provider "cloudflare" {}

variable "cloudflare_account_id" {
  description = "Cloudflare account ID. Set with TF_VAR_cloudflare_account_id, never committed."
  type        = string
  sensitive   = true
}

module "platform" {
  source      = "../../modules/platform"
  account_id  = var.cloudflare_account_id
  environment = "production"
}

output "d1_database_id" {
  description = "ID of the D1 database, for the Worker's binding."
  value       = module.platform.d1_database_id
}
