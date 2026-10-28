#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

if ! command -v nfpm >/dev/null 2>&1; then
  echo "packaging: nfpm not found in PATH. Install it from https://nfpm.goreleaser.com/install/" >&2
  exit 1
fi

version="$(tr -d '[:space:]' < VERSION)"
if [[ -z "$version" ]]; then
  echo "packaging: VERSION is empty" >&2
  exit 1
fi

export VERSION="$version"

./packaging/build-binary.sh

mkdir -p dist
deb="dist/mavlink-device-agent_${VERSION}_arm64.deb"
echo "packaging ${deb}"
nfpm package -f packaging/nfpm.yaml -p deb -t dist/

if [[ ! -f "$deb" ]]; then
  echo "packaging: expected ${deb} after nfpm package" >&2
  exit 1
fi

ls -lh "$deb"
