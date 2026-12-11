#!/usr/bin/env bash
# Check that local tools are the versions CI pins, so a local `make ci` runs
# the same checks as CI. The versions are read from ci.yml's env
# (<TOOL>_VERSION), never repeated here.
#
# The Makefile runs each tool and passes what it printed, because its tool
# variables may hold a whole command (e.g. a `docker run ...`):
#
# Usage: scripts/check-tool-versions.sh TOOL OUTPUT [TOOL OUTPUT ...]
#   e.g. check-tool-versions.sh terraform "$(terraform version)" helm "$(helm version --short)"
# The first x.y.z in OUTPUT is the local version; TOOL selects ci.yml's
# <TOOL>_VERSION (terraform: TERRAFORM_VERSION).
#
# Environment:
#   CI_WORKFLOW  path of ci.yml (default: terraform/.github/workflows/ci.yml,
#                or .github/workflows/ci.yml at the repository root)
set -euo pipefail

TF_DIR=$(cd "$(dirname "$0")/.." && pwd)

die() { printf 'error: %s\n' "$*" >&2; exit 2; }

((${#} > 0 && ${#} % 2 == 0)) || die "usage: $0 TOOL OUTPUT [TOOL OUTPUT ...]"

if [[ -z ${CI_WORKFLOW:-} ]]; then
  for CI_WORKFLOW in "$TF_DIR/.github/workflows/ci.yml" "$TF_DIR/../.github/workflows/ci.yml"; do
    [[ -f $CI_WORKFLOW ]] && break
  done
fi
[[ -f $CI_WORKFLOW ]] || die "ci.yml not found; set CI_WORKFLOW"

# A top-level env value of ci.yml, without quotes or a leading v.
ci_version() { # key
  sed -nE "s/^  $1: *[\"']?v?([^\"' ]+)[\"']?\$/\1/p" "$CI_WORKFLOW"
}

mismatches=0
while (($#)); do
  tool=$1 output=$2
  shift 2
  key="$(tr '[:lower:]-' '[:upper:]_' <<<"$tool")_VERSION"
  expected=$(ci_version "$key")
  [[ -n $expected ]] || die "ci.yml sets no $key"
  actual=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$output" | head -n 1 || true)
  if [[ -z $actual ]]; then
    printf 'error: %s: no version found (is it installed?); CI uses %s (%s in ci.yml)\n' "$tool" "$expected" "$key" >&2
    mismatches=$((mismatches + 1))
  elif [[ $actual != "$expected" ]]; then
    printf 'error: %s %s found, CI uses %s (%s in ci.yml)\n' "$tool" "$actual" "$expected" "$key" >&2
    mismatches=$((mismatches + 1))
  else
    printf 'ok: %s %s\n' "$tool" "$actual"
  fi
done

if ((mismatches)); then
  cat >&2 <<'EOF'
Install the versions CI uses, or point the Make variables at containers, e.g.
  make ci TERRAFORM='docker run --rm -v "$(CURDIR):$(CURDIR)" -w "$(CURDIR)" hashicorp/terraform:<version>'
(docs/local-testing.md, "Running tools in Docker").
EOF
  exit 1
fi
