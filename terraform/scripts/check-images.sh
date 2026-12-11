#!/usr/bin/env bash
# Check that every container image in the given manifests can run on both node
# pools: pinned by digest (so what was checked is what runs), and a multi-arch
# image index with linux/amd64 and linux/arm64. An amd64-only image scheduled
# on Graviton crash-loops with `exec format error`.
#
# Reads the registry (docker buildx imagetools inspect); needs no login for
# public images. validate-manifests.sh runs it on examples/.
#
# Usage: scripts/check-images.sh MANIFEST...
# Environment:
#   DOCKER  docker binary (default: docker)
# Needs jq.
set -euo pipefail

DOCKER=${DOCKER:-docker}
REQUIRED_PLATFORMS=(linux/amd64 linux/arm64)

(($#)) || { printf 'Usage: %s MANIFEST...\n' "$0" >&2; exit 2; }

err() { printf 'error: %s\n' "$*" >&2; errors=$((errors + 1)); }

# The value of every `image:` field, unquoted, without a trailing comment.
images=$(sed -nE "s/^[[:space:]-]*image:[[:space:]]*['\"]?([^'\"[:space:]#]+).*/\1/p" "$@" | sort -u)
[[ -n $images ]] || { printf 'error: no image: found in %s\n' "$*" >&2; exit 1; }

errors=0
for image in $images; do
  if [[ ! $image =~ @sha256:[0-9a-f]{64}$ ]]; then
    err "$image is not pinned by digest: append @sha256:<index digest> (docker buildx imagetools inspect $image)"
    continue
  fi
  if ! raw=$("$DOCKER" buildx imagetools inspect --raw "$image"); then
    err "cannot inspect $image"
    continue
  fi
  # Attestation manifests carry the platform unknown/unknown; they are not images.
  if ! platforms=$(jq -r '.manifests[]?.platform | select(. != null and .os != "unknown") | "\(.os)/\(.architecture)"' <<<"$raw"); then
    err "cannot parse the manifest of $image"
    continue
  fi
  if [[ -z $platforms ]]; then
    err "$image is not a multi-arch image index; pin the digest of an index with ${REQUIRED_PLATFORMS[*]}"
    continue
  fi
  missing=()
  for platform in "${REQUIRED_PLATFORMS[@]}"; do
    grep -qx -- "$platform" <<<"$platforms" || missing+=("$platform")
  done
  if ((${#missing[@]})); then
    err "$image has no ${missing[*]} image (it has: $(sort -u <<<"$platforms" | paste -sd ' ' -))"
    continue
  fi
  printf 'ok: %s (%s)\n' "$image" "${REQUIRED_PLATFORMS[*]}"
done

((errors == 0)) || { printf '%d image(s) cannot run on both node pools\n' "$errors" >&2; exit 1; }
