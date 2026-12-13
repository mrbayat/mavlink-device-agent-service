#!/usr/bin/env bash
# Build dist/mavlink-device-agent-<VERSION>.zip (deb + installer/), no macOS metadata.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

version="$(tr -d '[:space:]' < VERSION)"
if [[ -z "${version}" ]]; then
  echo "packaging: VERSION is empty" >&2
  exit 1
fi

if ! command -v nfpm >/dev/null 2>&1; then
  echo "packaging: nfpm not found in PATH" >&2
  exit 1
fi

./packaging/build-deb.sh

deb="dist/mavlink-device-agent_${version}_arm64.deb"
[[ -f "${deb}" ]] || { echo "missing ${deb}" >&2; exit 1; }
[[ -f installer/install.sh ]] || { echo "missing installer/install.sh" >&2; exit 1; }

stage="$(mktemp -d "${TMPDIR:-/tmp}/mavlink-dist-pi.XXXXXX")"
cleanup() { rm -rf "${stage}"; }
trap cleanup EXIT

mkdir -p "${stage}/installer"
cp -f "${deb}" "${stage}/"
cp -f installer/install.sh "${stage}/installer/install.sh"
chmod 0755 "${stage}/installer/install.sh"
printf '%s\n' "${version}" > "${stage}/installer/VERSION"

zip_name="mavlink-device-agent-${version}.zip"
zip_path="dist/${zip_name}"
rm -f "${zip_path}"

export COPYFILE_DISABLE=1
export COPY_EXTENDED_ATTRIBUTES_DISABLE=1

IMAGE="${INSTALL_VIDEO_TEST_IMAGE:-debian:bookworm-slim}"
if command -v docker >/dev/null 2>&1; then
  # Zip inside Debian so AppleDouble / xattrs never appear.
  docker run --rm \
    -v "${stage}:/work:ro" \
    -v "${root}/dist:/out" \
    -w /work \
    "${IMAGE}" \
    bash -c "apt-get update -qq >/dev/null && apt-get install -y -qq zip unzip >/dev/null && \
      zip -X -r \"/out/${zip_name}\" mavlink-device-agent_${version}_arm64.deb installer/install.sh installer/VERSION && \
      if unzip -Z1 \"/out/${zip_name}\" | grep -E '__MACOSX|(^|/)\\._'; then exit 1; fi"
else
  (
    cd "${stage}"
    zip -X -r "${root}/${zip_path}" \
      "mavlink-device-agent_${version}_arm64.deb" \
      installer/install.sh \
      installer/VERSION
  )
fi

[[ -f "${zip_path}" ]] || { echo "failed to write ${zip_path}" >&2; exit 1; }

# Exactly one .deb at zip top level; required installer files present.
deb_count=0
has_install=0
has_ver=0
while IFS= read -r e; do
  [[ -n "${e}" ]] || continue
  case "${e}" in
    *.deb)
      deb_count=$((deb_count + 1))
      case "${e}" in
        */*) echo "deb must be top-level: ${e}" >&2; exit 1 ;;
      esac
      ;;
    installer/install.sh) has_install=1 ;;
    installer/VERSION) has_ver=1 ;;
    __MACOSX/*|*/._*) echo "macOS metadata in zip: ${e}" >&2; exit 1 ;;
  esac
done < <(unzip -Z1 "${zip_path}" | sort)
[[ "${deb_count}" -eq 1 ]] || { echo "expected exactly one .deb in zip, got ${deb_count}" >&2; exit 1; }
[[ "${has_install}" -eq 1 && "${has_ver}" -eq 1 ]] || { echo "zip missing installer files" >&2; exit 1; }

# Refuse a zip whose installer is not byte-identical to the working tree.
src_installer="installer/install.sh"
src_hash="$(shasum -a 256 "${src_installer}" | awk '{print $1}')"
zip_hash="$(unzip -p "${zip_path}" installer/install.sh | shasum -a 256 | awk '{print $1}')"
if [[ "${src_hash}" != "${zip_hash}" ]]; then
  echo "packaging: zipped installer/install.sh hash ${zip_hash} != source ${src_hash}" >&2
  rm -f "${zip_path}"
  exit 1
fi

size="$(wc -c < "${zip_path}" | tr -d ' ')"
sum="$(shasum -a 256 "${zip_path}" | awk '{print $1}')"
echo "wrote ${zip_path}"
echo "size_bytes=${size}"
echo "sha256=${sum}"
echo "installer_sha256=${src_hash}"
unzip -l "${zip_path}"
