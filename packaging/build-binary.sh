#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

version="$(tr -d '[:space:]' < VERSION)"
if [[ -z "$version" ]]; then
  echo "packaging: VERSION is empty" >&2
  exit 1
fi

mkdir -p dist
out="dist/mavlink-device-agent"

echo "building ${out} (linux/arm64, version ${version})"
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o "$out" ./cmd/agent
chmod 0755 "$out"
# Video is the same binary (subcommand); the deb installs a symlink. Do not duplicate.
rm -f dist/mavlink-device-agent-video

ls -lh "$out"
if command -v file >/dev/null 2>&1; then
  file "$out"
fi
