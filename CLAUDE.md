# icc-subs-infra

Terraform for Subs on Cloudflare. Plan and standards: `../icc-subs-hq/PLAN.md`.

- `modules/platform`: the resources one environment needs.
- `envs/staging`, `envs/production`: one root per environment.
- `scripts/validate.sh`: validates every environment without credentials.

## Rules

- Never run `terraform apply` or `terraform destroy` without the user asking for that exact
  action in the conversation. `plan` and `validate` are fine.
- Account IDs, API tokens, state files and `.tfvars` are never committed. Supply them through
  environment variables (`CLOUDFLARE_API_TOKEN`, `TF_VAR_cloudflare_account_id`).
- Pin provider versions. Commit `.terraform.lock.hcl`.
- Every variable and output has a description.
- Stripe products and prices already exist in the club's Stripe account, created by the
  older `cc-demo` project. Do not recreate them here; import them when Subs takes over.
