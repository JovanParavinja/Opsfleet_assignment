#!/usr/bin/env bash
# Print the fingerprint of a saved Terraform plan: the SHA-256 of the resource
# changes it would make.
#
# deploy.yml computes it twice. The plan job fingerprints the plan that the
# production reviewers read; the apply job plans again, with the state lock,
# and applies only if its own plan has the same fingerprint. Only the hash
# crosses between the jobs: the plan file itself holds unencrypted state and
# configuration values, sensitive ones included.
#
# What counts: for every resource that would be created, updated, replaced or
# deleted, its address, the actions, and the values before and after,
# including which values stay unknown until apply. No-op entries and data
# source reads are left out, since they change nothing. Keys are sorted, so
# only content changes the fingerprint, never formatting.
#
# Usage: scripts/plan-fingerprint.sh PLAN_FILE
# Environment:
#   TERRAFORM  terraform binary (default: terraform)
# Needs jq, and sha256sum or shasum.
set -euo pipefail

TERRAFORM=${TERRAFORM:-terraform}
plan_file=${1:?usage: plan-fingerprint.sh PLAN_FILE}

FILTER='[.resource_changes[]?
  | select(.change.actions != ["no-op"] and .change.actions != ["read"])
  | {address, actions: .change.actions, before: .change.before,
     after: .change.after, after_unknown: .change.after_unknown}]
  | sort_by(.address)'

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi
}

# Step by step, so that a plan that cannot be read fails the script instead of
# fingerprinting empty input.
plan_json=$("$TERRAFORM" show -json "$plan_file")
changes=$(jq -cS "$FILTER" <<<"$plan_json")
digest=$(printf '%s\n' "$changes" | sha256)
printf '%s\n' "${digest%% *}"
