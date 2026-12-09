#!/usr/bin/env bash
# Render every architecture diagram to PNG inside Docker, so the only local
# requirement is Docker. Works on Linux, macOS and Git Bash on Windows.
#
#   ./render.sh            render all diagrams
#   ./render.sh hld dr     render only the named ones
set -euo pipefail

cd "$(dirname "$0")"

IMAGE="innovate-arch-diagrams:local"
if [ "$#" -gt 0 ]; then
  diagrams=("$@")
else
  diagrams=(hld accounts network dr)
fi

# Git Bash: keep MSYS from rewriting container paths and hand Docker a Windows path.
export MSYS_NO_PATHCONV=1
host_dir="$(pwd -W 2>/dev/null || pwd)"

echo "Building renderer image ${IMAGE} ..."
docker build --quiet --tag "$IMAGE" . >/dev/null

docker run --rm \
  --user "$(id -u):$(id -g)" \
  --env HOME=/tmp \
  --volume "${host_dir}:/diagrams" \
  --workdir /diagrams \
  "$IMAGE" \
  sh -ec 'for d in "$@"; do echo "Rendering $d.png"; python "$d.py"; done' sh "${diagrams[@]}"

echo "Done."
