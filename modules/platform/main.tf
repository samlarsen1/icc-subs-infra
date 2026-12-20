# Everything Subs needs on Cloudflare for one environment.
# The Worker itself is deployed by icc-subs-api's pipeline with wrangler, not from here.

resource "cloudflare_d1_database" "ledger" {
  account_id = var.account_id
  name       = "icc-subs-${var.environment}"
}
