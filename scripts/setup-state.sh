#!/usr/bin/env bash
# Declares the Google Cloud project and buckets that hold Terraform state and database backups.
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
#
# Each bucket also holds the nightly copies of that environment's database, under backups/, which
# are deleted after two weeks. The backup workflow in icc-subs-api proves who it is with GitHub's
# own identity, so there is no Google key to store or leak. All it can do is add a file there.
set -euo pipefail

location="EUROPE-WEST2"
# How long Google can bring back a deleted file. It is the shortest allowed, because it is added to
# the life of every backup. Older versions of the state are kept by versioning, not by this.
soft_delete_seconds=604800 # 7 days
backup_days=14
environments=(staging production)

# icc-subs-api on GitHub. The number stays the same if the repo is renamed, and is never reused.
backup_repo_id=1504600764
# The GitHub environment each backup runs in. The live site's deploys will need an approval, and a
# nightly backup cannot wait for one, so it has an environment of its own.
declare -A backup_environments=([staging]=staging [production]=production-backup)
pool="github"
provider="github-actions"
provider_condition="assertion.repository_id=='$backup_repo_id' && assertion.ref=='refs/heads/main'"
provider_job="assertion.repository_id + ':' + assertion.environment"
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

# Stops if Google does not answer. Taking that for "not linked" would list, and could make, a change
# to the billing of a working project.
billing_linked() {
  local enabled
  project_exists || return 1
  enabled="$(gcloud billing projects describe "$project" --format='value(billingEnabled)')" ||
    die "could not read the billing of $project, so nothing more was changed. Run this again"
  [[ "$enabled" == "True" ]]
}

service_enabled() {
  [[ -n "$(gcloud services list --enabled --project="$project" \
    --filter="config.name=$1" --format='value(config.name)' 2>/dev/null)" ]]
}

bucket_field() { gcloud storage buckets describe "gs://$1" --format="value($2)"; }

# Prints "role,member" for each member of the IAM policy read by the given command.
policy_members() {
  "$@" --flatten='bindings[].members' --format='csv[no-heading](bindings.role,bindings.members)'
}

# The same for a bucket, separated by tabs, with the condition on each grant.
bucket_members() {
  gcloud storage buckets get-iam-policy "gs://$1" --flatten='bindings[].members' \
    --format='value(bindings.role,bindings.members,bindings.condition.expression)'
}

pool_path() {
  echo "projects/$(gcloud projects describe "$project" --format='value(projectNumber)')/locations/global/workloadIdentityPools/$pool"
}

lifecycle_rules() {
  printf '{"rule":[{"action":{"type":"Delete"},"condition":{"age":%s,"matchesPrefix":["backups/"]}}]}' \
    "$backup_days"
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

link_billing() {
  [[ -n "$billing" ]] || die "no billing account to link. Run again with: $0 $project <billing-account-id>"
  gcloud billing projects link "$project" --billing-account="$billing"
}

set_lifecycle() {
  local file status=0
  # A real file, because gcloud cannot read one from a pipe.
  file="$(mktemp)"
  printf '{"lifecycle":%s}\n' "$(lifecycle_rules)" >"$file"
  gcloud storage buckets update "gs://$1" --lifecycle-file="$file" || status=$?
  rm -f "$file"
  return "$status"
}

# provider_command <create-oidc|update-oidc>
provider_command() {
  gcloud iam workload-identity-pools providers "$1" "$provider" --project="$project" \
    --location=global --workload-identity-pool="$pool" \
    --issuer-uri="https://token.actions.githubusercontent.com" \
    --attribute-mapping="google.subject=assertion.sub,attribute.job=$provider_job" \
    --attribute-condition="$provider_condition"
}

write_backend_config() { backend_config "$2" >"$1"; }

# setting <bucket> <field> <declared value> <flag>
setting() {
  local actual
  actual="$(bucket_field "$1" "$2")"
  [[ "$actual" == "$3" ]] ||
    change "gs://$1: $2 from '${actual:-unset}' to '$3'" gcloud storage buckets update "gs://$1" "$4"
}

converge_access() {
  local bucket="$1" env="$2" members role member condition
  local tab=$'\t' own_role="roles/storage.objectUser" backup_role="roles/storage.objectCreator"
  local backup_member backup_condition granted=false regrant=false
  members="$(bucket_members "$bucket")"
  backup_condition="resource.name.startsWith('projects/_/buckets/$bucket/objects/backups/')"
  backup_member=""
  if [[ -n "$pool_name" ]]; then
    backup_member="principalSet://iam.googleapis.com/$pool_name/attribute.job/$backup_repo_id:${backup_environments[$env]}"
  fi

  # Grant before removing, so a failure part way cannot lock this account out.
  while IFS=$tab read -r role member condition; do
    [[ "$role$tab$member$tab$condition" == "$own_role$tab$me$tab" ]] && break
  done <<<"$members"
  [[ "$role" == "$own_role" && "$member" == "$me" && -z "$condition" ]] ||
    change "gs://$bucket: grant $own_role to $me" \
      gcloud storage buckets add-iam-policy-binding "gs://$bucket" \
      --member="$me" --role="$own_role" --condition=None

  while IFS=$tab read -r role member condition; do
    case "$role$tab$member$tab$condition" in
      "$tab$tab" | "$own_role$tab$me$tab") ;;
      "$backup_role$tab$backup_member$tab$backup_condition") granted=true ;;
      "roles/storage.legacyBucketOwner${tab}projectOwner:$project$tab") ;;
      "roles/storage.legacyObjectOwner${tab}projectOwner:$project$tab") ;;
      *)
        change "gs://$bucket: remove $role from $member" \
          gcloud storage buckets remove-iam-policy-binding "gs://$bucket" \
          --member="$member" --role="$role" --all
        # That takes away every grant of this role to this member, so give back the declared one.
        [[ "$role,$member" != "$backup_role,$backup_member" ]] || regrant=true
        ;;
    esac
  done < <(sort -u <<<"$members")

  [[ "$granted" == true && "$regrant" == false ]] ||
    change "gs://$bucket: let the backup in '${backup_environments[$env]}' add files under backups/" \
      gcloud storage buckets add-iam-policy-binding "gs://$bucket" \
      --member="$backup_member" --role="$backup_role" \
      --condition="title=backups-only,expression=$backup_condition"
}

converge_identity() {
  local settings
  pool_name=""
  if ! service_enabled iam.googleapis.com || ! service_enabled sts.googleapis.com; then
    change "project $project: turn on sign-in for GitHub workflows" \
      gcloud services enable iam.googleapis.com sts.googleapis.com --project="$project"
  fi
  if [[ "$mode" == plan ]] && ! service_enabled iam.googleapis.com; then
    change "project $project: trust the backup workflow in icc-subs-api, on main only" true
    return 0
  fi
  if ! gcloud iam workload-identity-pools describe "$pool" --project="$project" \
    --location=global >/dev/null 2>&1; then
    change "project $project: add a place for GitHub identities" \
      gcloud iam workload-identity-pools create "$pool" --project="$project" --location=global \
      --display-name="GitHub Actions"
    [[ "$mode" == apply ]] || return 0
  fi
  if ! settings="$(gcloud iam workload-identity-pools providers describe "$provider" \
    --project="$project" --location=global --workload-identity-pool="$pool" --format=json 2>/dev/null)"; then
    change "project $project: trust the backup workflow in icc-subs-api, on main only" \
      provider_command create-oidc
  elif ! grep -Fq "\"attributeCondition\": \"$provider_condition\"" <<<"$settings" ||
    ! grep -Fq "\"attribute.job\": \"$provider_job\"" <<<"$settings" ||
    ! grep -Fq '"issuerUri": "https://token.actions.githubusercontent.com"' <<<"$settings"; then
    change "project $project: correct which workflow is trusted" provider_command update-oidc
  fi
  pool_name="$(pool_path)"
}

converge_bucket() {
  local bucket="$1" env="$2" actual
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
  actual="$(gcloud storage buckets describe "gs://$bucket" --format='json(lifecycle_config)' | tr -d ' \n')"
  [[ "$actual" == "{\"lifecycle_config\":$(lifecycle_rules)}" ]] ||
    change "gs://$bucket: delete files under backups/ after $backup_days days, and nothing else" \
      set_lifecycle "$bucket"
  converge_access "$bucket" "$env"
}

converge() {
  local env file buckets=""
  changes=0
  project_exists || change "project $project: create" create_project
  billing_linked || change "project $project: link billing account $billing" link_billing
  if service_enabled storage.googleapis.com; then
    buckets="$(gcloud storage buckets list --project="$project" --format='value(name)')"
  else
    change "project $project: turn on Cloud Storage" \
      gcloud services enable storage.googleapis.com --project="$project"
    [[ "$mode" == plan ]] ||
      buckets="$(gcloud storage buckets list --project="$project" --format='value(name)')"
  fi
  converge_identity
  for env in "${environments[@]}"; do
    converge_bucket "$project-$env" "$env"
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

echo
echo "For the nightly backup, add these secrets to icc-subs-api on GitHub, in the environment named:"
for env in "${environments[@]}"; do
  echo "  ${backup_environments[$env]}"
  echo "    BACKUP_BUCKET                      $project-$env"
  echo "    GOOGLE_WORKLOAD_IDENTITY_PROVIDER  $pool_name/providers/$provider"
done
