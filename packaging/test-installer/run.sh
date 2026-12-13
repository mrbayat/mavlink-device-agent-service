#!/usr/bin/env bash
# Host entry: run installer container tests.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IMAGE="${INSTALL_VIDEO_TEST_IMAGE:-debian:bookworm-slim}"
cd "${ROOT}"
[[ -f installer/install.sh ]] || { echo "missing installer/install.sh" >&2; exit 1; }

docker run --rm --privileged \
  -v "${ROOT}:/src:ro" \
  -e MAVLINK_INSTALLER_SKIP_ARCH=1 \
  -w /src \
  "${IMAGE}" \
  bash /src/packaging/test-installer/inner.sh

echo "ALL make test-installer PASS" >&2
