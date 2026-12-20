# icc-subs-infra

Subs infrastructure: Terraform for Cloudflare, for Ickleford Cricket Club's payments system.
The plan and standards are in [icc-subs-hq](https://github.com/samlarsen1/icc-subs-hq).

Status: scaffold. One module that creates the D1 database, and a root for each of staging and
production. Nothing has been applied.

```sh
scripts/validate.sh     # no credentials needed
tflint --init && tflint --recursive
```

## Not decided yet

- **State backend.** Options are a Cloudflare R2 bucket (S3-compatible) or HCP Terraform's
  free tier. Until one is chosen, nothing should be applied.
- **Stripe.** Products and prices currently live in `cc-demo`'s Terraform. They move here
  when Subs replaces the Payment Links.
- DNS, WAF rules, Queues and R2 buckets are added as the API needs them.
