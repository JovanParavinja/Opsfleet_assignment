#!/usr/bin/env bash
# Make sure the EC2 Spot service-linked role exists in the account.
#
# EC2 needs AWSServiceRoleForEC2Spot to launch Spot instances. AWS creates it
# the first time Spot is used from the console, so a fresh or API-only account
# may lack it, and then every Spot launch by Karpenter fails. The role is
# account-wide and often already exists, so it is created here, idempotently,
# rather than managed by Terraform (which would fail with "already exists").
#
# Usage: scripts/ensure-spot-slr.sh
# Environment:
#   DRY_RUN=1  print the commands instead of running them
#   AWS        AWS CLI binary (default: aws)
set -euo pipefail

AWS=${AWS:-aws}
DRY_RUN=${DRY_RUN:-0}
ROLE_NAME=AWSServiceRoleForEC2Spot

get_role=("$AWS" iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text)
create_role=("$AWS" iam create-service-linked-role --aws-service-name spot.amazonaws.com --query Role.Arn --output text)

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [[ $DRY_RUN == 1 ]]; then
  printf '+ %s\n' "${get_role[*]}"
  log "only if the role does not exist yet:"
  printf '+ %s\n' "${create_role[*]}"
  exit 0
fi

if output=$("${get_role[@]}" 2>&1); then
  log "EC2 Spot service-linked role already exists: $output"
  exit 0
fi
case $output in
  *NoSuchEntity*) ;;
  *) die "cannot check for the $ROLE_NAME role: $output" ;;
esac

log "Creating the EC2 Spot service-linked role ($ROLE_NAME)"
if output=$("${create_role[@]}" 2>&1); then
  log "Created $output"
  exit 0
fi
case $output in
  *"has been taken"*) log "$ROLE_NAME was created concurrently: nothing to do" ;;
  *) die "cannot create the $ROLE_NAME role: $output" ;;
esac
