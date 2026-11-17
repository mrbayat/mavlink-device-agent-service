#!/usr/bin/env bash
# Phase 0 — unprotected LTE-like uplink shaping on the Pi (no prioritisation).
# Requires sudo. Uses HTB root + TBF-like rate limit (pure rate cap).
set -euo pipefail

ACTION=""
RATE=""
IFACE=""

usage() {
  cat <<'EOF'
Usage:
  sudo ./uplink-shape.sh --apply --rate 4mbit --iface <if>
  sudo ./uplink-shape.sh --clear --iface <if>
  ./uplink-shape.sh --show --iface <if>

Applies a simple rate limit on egress (HTB). No DSCP / CAKE / prioritisation —
this is the unprotected case for M2L/M3L. Always --clear after measurements.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) ACTION=apply; shift ;;
    --clear) ACTION=clear; shift ;;
    --show) ACTION=show; shift ;;
    --rate) RATE="$2"; shift 2 ;;
    --iface) IFACE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$ACTION" || -z "$IFACE" ]]; then
  echo "required: --apply|--clear|--show and --iface" >&2
  usage >&2
  exit 2
fi

if [[ ! -d "/sys/class/net/${IFACE}" ]]; then
  echo "unknown iface: ${IFACE} (not in /sys/class/net)" >&2
  echo "available:" >&2
  ls /sys/class/net >&2
  exit 1
fi

show_qdisc() {
  echo "==> current qdisc on ${IFACE}:"
  tc qdisc show dev "$IFACE" || true
  echo "==> current class on ${IFACE}:"
  tc class show dev "$IFACE" 2>/dev/null || true
}

case "$ACTION" in
  show)
    show_qdisc
    exit 0
    ;;
  clear)
    echo "==> clearing qdisc on ${IFACE}"
    # Idempotent: delete root if present
    if tc qdisc show dev "$IFACE" | grep -qE '^(qdisc )?htb |^(qdisc )?tbf |^(qdisc )?cake | root '; then
      tc qdisc del dev "$IFACE" root 2>/dev/null || true
    else
      # Still try del; ignore missing
      tc qdisc del dev "$IFACE" root 2>/dev/null || true
    fi
    show_qdisc
    echo "==> clear done"
    ;;
  apply)
    if [[ -z "$RATE" ]]; then
      echo "--apply requires --rate (e.g. 4mbit)" >&2
      exit 2
    fi
    if [[ "$(id -u)" -ne 0 ]]; then
      echo "must run as root (sudo) for --apply/--clear" >&2
      exit 1
    fi
    echo "==> applying unprotected rate limit rate=${RATE} on ${IFACE}"
    # Replace any existing root (idempotent re-apply)
    tc qdisc del dev "$IFACE" root 2>/dev/null || true
    # HTB root + one class at RATE. No priority classes.
    tc qdisc add dev "$IFACE" root handle 1: htb default 10
    tc class add dev "$IFACE" parent 1: classid 1:10 htb rate "$RATE" ceil "$RATE"
    # Optional leaf pfifo for fairness among flows without prioritising MAVLink
    tc qdisc add dev "$IFACE" parent 1:10 handle 10: pfifo limit 128
    show_qdisc
    echo "==> apply done (remember: sudo $0 --clear --iface ${IFACE})"
    ;;
esac
