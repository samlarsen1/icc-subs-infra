#!/usr/bin/env bash
# Declares the Google Cloud project and buckets that hold Terraform state.
#
# Usage: scripts/setup-state.sh <project-id> [billing-account-id]
#
# Works like terraform apply: compares what exists with what is declared here, lists the
# differences, asks, changes only those, then compares again. With no differences it changes
# nothing and does not ask, so it can be run as often as you like.
#
# Declares one private, versioned bucket per environment, and the matching
# envs/<environment>/backend.hcl, which git ignores. State can contain secrets, so any
# access to the buckets that is not declared here is removed.
set -euo pipefail

location="EUROPE-WEST2"
soft_delete_seconds=2592000 # 30 days
environments=(staging production)
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() {
  echo "error: $*" >&2
  exit 1
}

project="${1:-}"
billing="${2:-}"
[[ -n "$project" && $# -le 2 ]] || die "usage: scripts/setup-state.sh <project-id> [billing-account-id]"
[[ "$project" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] ||
  die "project ID must be 6 to 30 lowercase letters, digits or hyphens, starting with a letter"
command -v gcloud >/dev/null || die "gcloud is not installed"

# Sign in, only if there is no working session.
gcloud auth print-access-token >/dev/null 2>&1 || gcloud auth login
account="$(gcloud config get-value account 2>/dev/null)"
[[ "$account" == *@* ]] || die "no Google account is selected. Run: gcloud auth login"
case "$account" in
  *.gserviceaccount.com) me="serviceAccount:$account" ;;
  *) me="user:$account" ;;
esac
# From here on, fail instead of stopping at a gcloud question.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

# --- Reading what exists -----------------------------------------------------------------

project_exists() { gcloud projects describe "$project" >/dev/null 2>&1; }

billing_linked() {
  [[ "$(gcloud billing projects describe "$project" --format='value(billingEnabled)' 2>/dev/null)" == "True" ]]
}

storage_enabled() {
  [[ -n "$(gcloud services list --enabled --project="$project" \
    --filter='config.name=storage.googleapis.com' --format='value(config.name)' 2>/dev/null)" ]]
}

bucket_field() { gcloud storage buckets describe "gs://$1" --format="value($2)"; }

# Prints "role,member" for each member of the IAM policy read by the given command.
policy_members() {
  "$@" --flatten='bindings[].members' --format='csv[no-heading](bindings.role,bindings.members)'
}

backend_config() { printf 'bucket = "%s"\nprefix = "terraform/state"\n' "$1"; }

# --- Comparing and changing --------------------------------------------------------------

mode=plan
changes=0

# change <description> <command...>: lists the change, or makes it when applying.
change() {
  local description="$1"
  shift
  changes=$((changes + 1))
  echo "  ~ $description"
  [[ "$mode" == plan ]] || "$@" >/dev/null
}

create_project() {
  gcloud projects create "$project" --name="Subs Terraform state" --no-enable-cloud-apis ||
    die "could not create the project. IDs are unique across Google, so try another one"
}

link_billing() { gcloud billing projects link "$project" --billing-account="$billing"; }

write_backend_config() { backend_config "$2" >"$1"; }

# setting <bucket> <field> <declared value> <flag>
setting() {
  local actual
  actual="$(bucket_field "$1" "$2")"
  [[ "$actual" == "$3" ]] ||
    change "gs://$1: $2 from '${actual:-unset}' to '$3'" gcloud storage buckets update "gs://$1" "$4"
}

converge_access() {
  local bucket="$1" members role member mine=false
  local own_role="roles/storage.objectUser"
  members="$(policy_members gcloud storage buckets get-iam-policy "gs://$bucket")"

  # Grant before removing, so a failure part way cannot lock this account out.
  grep -Fxq "$own_role,$me" <<<"$members" && mine=true
  [[ "$mine" == true ]] ||
    change "gs://$bucket: grant $own_role to $me" \
      gcloud storage buckets add-iam-policy-binding "gs://$bucket" \
      --member="$me" --role="$own_role" --condition=None

  while IFS=, read -r role member; do
    case "$role,$member" in
      , | "$own_role,$me") ;;
      "roles/storage.legacyBucketOwner,projectOwner:$project") ;;
      "roles/storage.legacyObjectOwner,projectOwner:$project") ;;
      *)
        change "gs://$bucket: remove $role from $member" \
          gcloud storage buckets remove-iam-policy-binding "gs://$bucket" \
          --member="$member" --role="$role" --all
        ;;
    esac
  done < <(sort -u <<<"$members")
}

converge_bucket() {
  local bucket="$1" actual
  if ! grep -Fxq "$bucket" <<<"$buckets"; then
    change "gs://$bucket: create in $location, private to $account" \
      gcloud storage buckets create "gs://$bucket" --project="$project" --location="$location" \
      --uniform-bucket-level-access --public-access-prevention
    [[ "$mode" == apply ]] || return 0
  fi

  actual="$(bucket_field "$bucket" location)"
  [[ "$actual" == "$location" ]] ||
    die "gs://$bucket is in $actual, not $location. A bucket cannot be moved, so this needs sorting out by hand"
  setting "$bucket" public_access_prevention enforced --public-access-prevention
  setting "$bucket" uniform_bucket_level_access True --uniform-bucket-level-access
  setting "$bucket" versioning_enabled True --versioning
  setting "$bucket" soft_delete_policy.retentionDurationSeconds "$soft_delete_seconds" \
    "--soft-delete-duration=${soft_delete_seconds}s"
  converge_access "$bucket"
}

converge() {
  local env file buckets=""
  changes=0
  project_exists || change "project $project: create" create_project
  billing_linked || change "project $project: link billing account $billing" link_billing
  if storage_enabled; then
    buckets="$(gcloud storage buckets list --project="$project" --format='value(name)')"
  else
    change "project $project: turn on Cloud Storage" \
      gcloud services enable storage.googleapis.com --project="$project"
    [[ "$mode" == plan ]] ||
      buckets="$(gcloud storage buckets list --project="$project" --format='value(name)')"
  fi
  for env in "${environments[@]}"; do
    converge_bucket "$project-$env"
    file="$root/envs/$env/backend.hcl"
    [[ -f "$file" && "$(<"$file")" == "$(backend_config "$project-$env")" ]] ||
      change "envs/$env/backend.hcl: write" write_backend_config "$file" "$project-$env"
  done
}

# --- Run ---------------------------------------------------------------------------------

echo "Google account: $account"
echo "Project:        $project"
echo

# Buckets need billing. Settle which account before showing the plan.
if [[ -z "$billing" ]] && ! billing_linked; then
  accounts="$(gcloud billing accounts list --filter='open=true' --format='value(name.basename())')"
  [[ -n "$accounts" ]] || die "no open billing account found for $account"
  if [[ "$(wc -l <<<"$accounts")" -ne 1 ]]; then
    gcloud billing accounts list --filter='open=true'
    die "more than one billing account. Run again with: $0 $project <billing-account-id>"
  fi
  billing="$accounts"
fi

echo "Comparing with the declared setup"
converge
if [[ "$changes" -eq 0 ]]; then
  echo "  no changes, everything matches"
else
  echo
  read -r -p "Make these $changes change(s)? [y/N] " answer || answer=""
  [[ "$answer" == [yY] ]] || die "cancelled, nothing changed"
  echo "Applying"
  mode=apply
  converge
  echo "Comparing again"
  mode=plan
  converge
  [[ "$changes" -eq 0 ]] || die "still not matching. Do not store state here until this is resolved"
  echo "  everything matches"
fi

# Reported, not removed: taking away project access could break something set up on purpose.
members="$(policy_members gcloud projects get-iam-policy "$project")"
others="$(grep -vFx "roles/owner,$me" <<<"$members" || true)"
if [[ -n "$others" ]]; then
  echo
  echo "Project access that is not declared here (role,member):"
  echo "$others"
  die "review this access and remove what should not be there"
fi

# Terraform uses its own Google sign-in, separate from the gcloud one above.
if ! gcloud auth application-default print-access-token >/dev/null 2>&1; then
  echo "Signing in again so that Terraform can reach the buckets"
  env -u CLOUDSDK_CORE_DISABLE_PROMPTS gcloud auth application-default login
fi

echo
echo "Connect each environment to its bucket, if you have not already, with:"
for env in "${environments[@]}"; do
  echo "  terraform -chdir=envs/$env init -backend-config=backend.hcl"
done
