# icc-subs-infra

Subs infrastructure: Terraform for Cloudflare, for Ickleford Cricket Club's payments system.
The plan and standards are in [icc-subs-hq](https://github.com/samlarsen1/icc-subs-hq).

Status: scaffold. One module that creates the D1 database, and a root for each of staging and
production. Staging was applied on 2026-12-26. Production has not been applied.

```sh
scripts/validate.sh     # no credentials needed
tflint --init && tflint --recursive
```

## State

State is kept in Google Cloud Storage, away from Cloudflare, in one private bucket per
environment. State can contain secrets, so limit who can read the buckets. This script creates
them, and corrects any setting that has drifted when run again:

```sh
scripts/setup-state.sh <project-id> [billing-account-id]
terraform -chdir=envs/staging init -backend-config=backend.hcl
```

## Backups

`icc-subs-api` copies the database to `backups/` in the same bucket every night. The script above
also sets that up: which workflow may add files there, and deleting them after 14 days. It prints
the two values to add to GitHub. `BACKUPS.md` in `icc-subs-api` explains restoring one.

A deleted file can be brought back for 7 days. That also applies to state, whose older versions
are kept as well.

## Stripe

Nothing in Stripe is managed here. The API creates each payment page from the session's own price,
so training sessions need no Stripe products. The winter nets products in the club's Stripe account
came from the older `cc-demo` project. Subs does not use them, and they do not move here.

## Not decided yet

- DNS, WAF rules and Queues are added as the API needs them.
