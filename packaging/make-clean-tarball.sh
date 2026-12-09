#!/usr/bin/env bash
# Build a gzip tarball with no Apple extended attributes / mac metadata.
# Args: <directory-to-archive> <output.tar.gz>
# The directory's basename becomes the archive root member.
set -euo pipefail

SRC_DIR="${1:?directory required}"
OUT_TGZ="${2:?output tarball required}"

SRC_DIR="$(cd "$(dirname "${SRC_DIR}")" && pwd)/$(basename "${SRC_DIR}")"
PARENT="$(dirname "${SRC_DIR}")"
BASE="$(basename "${SRC_DIR}")"
OUT_TGZ_ABS="$(cd "$(dirname "${OUT_TGZ}")" && pwd)/$(basename "${OUT_TGZ}")"

export COPYFILE_DISABLE=1
export COPY_EXTENDED_ATTRIBUTES_DISABLE=1

# Prefer building with GNU tar inside Debian so the archive never carries
# LIBARCHIVE.xattr.* Apple extended headers, regardless of the host tar.
IMAGE="${INSTALL_VIDEO_TEST_IMAGE:-debian:bookworm-slim}"
if command -v docker >/dev/null 2>&1; then
  docker run --rm \
    -v "${PARENT}:/work:ro" \
    -v "$(dirname "${OUT_TGZ_ABS}"):/out" \
    -w /work \
    "${IMAGE}" \
    bash -c "tar --owner=0 --group=0 --numeric-owner -czf \"/out/$(basename "${OUT_TGZ_ABS}")\" '${BASE}'"
  echo "wrote ${OUT_TGZ_ABS} (GNU tar in ${IMAGE})"
  exit 0
fi

# Fallback: host tar without xattrs / mac metadata (macOS bsdtar or GNU tar).
TAR_ARGS=(--owner=0 --group=0 --numeric-owner)
if tar --help 2>&1 | grep -q -- '--no-xattrs'; then
  TAR_ARGS+=(--no-xattrs)
fi
if tar --help 2>&1 | grep -q -- '--no-mac-metadata'; then
  TAR_ARGS+=(--no-mac-metadata)
fi
if tar --help 2>&1 | grep -q -- '--format=ustar'; then
  TAR_ARGS+=(--format=ustar)
fi

tar -C "${PARENT}" "${TAR_ARGS[@]}" -czf "${OUT_TGZ_ABS}" "${BASE}"
echo "wrote ${OUT_TGZ_ABS} (host tar)"
