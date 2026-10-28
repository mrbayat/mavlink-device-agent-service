#!/bin/sh
set -e

tarfile="${1:-}"
dest="${2:-/etc/mavlink-device-agent/certs}"

if [ -z "$tarfile" ] || [ ! -f "$tarfile" ]; then
  echo "usage: $0 device-<id>-certs.tar.gz [dest]" >&2
  exit 1
fi

mkdir -p "$dest"
tar -C "$dest" -xzf "$tarfile"
chown -R mavlink-agent:mavlink-agent "$dest"
chmod 0750 "$dest"
chmod 0640 "$dest"/*
