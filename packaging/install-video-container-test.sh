#!/usr/bin/env bash
# Container coverage: run install-video.sh as root with a real unit identity
# (setpriv), camera group, and readable temp config. Catches bugs that --root
# fake-root tests cannot (no user switch).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${INSTALL_VIDEO_TEST_IMAGE:-debian:bookworm-slim}"

if ! command -v docker >/dev/null 2>&1; then
  echo "TEST FAIL: docker not available" >&2
  exit 1
fi

echo "==> container install-video test (image=${IMAGE})" >&2
docker run --rm \
  --user root \
  -v "${ROOT_DIR}:/src:ro" \
  -e DEBIAN_FRONTEND=noninteractive \
  "${IMAGE}" \
  bash /src/packaging/install-video-container-inner.sh
echo "==> container install-video test PASS" >&2
