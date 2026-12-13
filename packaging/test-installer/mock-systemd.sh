#!/usr/bin/env bash
# Install lightweight systemctl/systemd-run/journalctl stubs for non-PID1 containers.
set -euo pipefail
STATE=/var/lib/mavlink-mock-systemd
mkdir -p "${STATE}/enabled" "${STATE}/active" /stubs/bin

cat > /stubs/bin/systemctl <<'EOF'
#!/bin/bash
set -euo pipefail
STATE=/var/lib/mavlink-mock-systemd
mkdir -p "$STATE/enabled" "$STATE/active"
cmd="${1:-}"
shift || true
case "$cmd" in
  daemon-reload|reset-failed) exit 0 ;;
  cat)
    unit="${1:-}"
    unit="${unit%.service}.service"
    for f in "/lib/systemd/system/${unit}" "/etc/systemd/system/${unit}" "/usr/lib/systemd/system/${unit}"; do
      [[ -f "$f" ]] && { cat "$f"; exit 0; }
    done
    exit 1
    ;;
  is-active)
    quiet=0
    [[ "${1:-}" == "--quiet" ]] && { quiet=1; shift; }
    unit="${1:-}"; unit="${unit%.service}.service"
    if [[ -f "$STATE/active/$unit" ]]; then
      [[ "$quiet" -eq 1 ]] && exit 0
      echo active; exit 0
    fi
    [[ "$quiet" -eq 1 ]] && exit 1
    echo inactive; exit 3
    ;;
  is-enabled)
    quiet=0
    [[ "${1:-}" == "--quiet" ]] && { quiet=1; shift; }
    unit="${1:-}"; unit="${unit%.service}.service"
    if [[ -f "$STATE/enabled/$unit" ]]; then
      [[ "$quiet" -eq 1 ]] && exit 0
      echo enabled; exit 0
    fi
    [[ "$quiet" -eq 1 ]] && exit 1
    echo disabled; exit 1
    ;;
  enable)
    now=0
    units=()
    for u in "$@"; do
      if [[ "$u" == "--now" ]]; then now=1; continue; fi
      [[ "$u" == --* ]] && continue
      units+=("${u%.service}.service")
    done
    for u in "${units[@]}"; do
      touch "$STATE/enabled/$u"
    done
    if [[ "$now" -eq 1 ]]; then
      for u in "${units[@]}"; do
        "$0" start "$u"
      done
    fi
    exit 0
    ;;
  disable)
    now=0
    units=()
    for u in "$@"; do
      if [[ "$u" == "--now" ]]; then now=1; continue; fi
      [[ "$u" == --* ]] && continue
      units+=("${u%.service}.service")
    done
    if [[ "$now" -eq 1 ]]; then
      for u in "${units[@]}"; do
        "$0" stop "$u"
      done
    fi
    for u in "${units[@]}"; do
      rm -f "$STATE/enabled/$u"
    done
    exit 0
    ;;
  start)
    unit="${1:-}"; unit="${unit%.service}.service"
    touch "$STATE/active/$unit"
    for f in "/lib/systemd/system/${unit}" "/etc/systemd/system/${unit}"; do
      if [[ -f "$f" ]]; then
        exe="$(awk -F= '/^ExecStart=/{print substr($0,index($0,"=")+1); exit}' "$f")"
        if [[ -n "$exe" ]]; then
          bash -c "$exe" >/tmp/mock-"${unit}".log 2>&1 &
          echo $! > "$STATE/active/${unit}.pid"
        fi
        break
      fi
    done
    exit 0
    ;;
  stop)
    unit="${1:-}"; unit="${unit%.service}.service"
    if [[ -f "$STATE/active/${unit}.pid" ]]; then
      kill "$(cat "$STATE/active/${unit}.pid")" 2>/dev/null || true
      rm -f "$STATE/active/${unit}.pid"
    fi
    rm -f "$STATE/active/$unit"
    exit 0
    ;;
  restart)
    "$0" stop "$@"
    "$0" start "$@"
    exit 0
    ;;
  status|--no-pager|--full)
    exit 0
    ;;
  show)
    # systemctl show -p User --value UNIT
    prop=""; value_only=0; unit=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -p) prop="$2"; shift 2 ;;
        --value) value_only=1; shift ;;
        *) unit="$1"; shift ;;
      esac
    done
    unit="${unit%.service}.service"
    file=""
    for f in "/lib/systemd/system/${unit}" "/etc/systemd/system/${unit}"; do
      [[ -f "$f" ]] && { file="$f"; break; }
    done
    [[ -n "$file" ]] || exit 1
    val="$(awk -F= -v p="$prop" '$1==p{print $2; exit}' "$file")"
    if [[ "$value_only" -eq 1 ]]; then
      echo "$val"
    else
      echo "${prop}=${val}"
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF

cat > /stubs/bin/systemd-run <<'EOF'
#!/bin/bash
# Ignore -p flags; run the command as the requested user when possible.
set -euo pipefail
user=""; group=""; cmd=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --quiet|--wait|--pipe|--collect) shift ;;
    -p)
      prop="$2"; shift 2
      case "$prop" in
        User=*) user="${prop#User=}" ;;
        Group=*) group="${prop#Group=}" ;;
      esac
      ;;
    --) shift; cmd=("$@"); break ;;
    *) cmd+=("$1"); shift ;;
  esac
done
if [[ ${#cmd[@]} -eq 0 ]]; then
  exit 0
fi
if [[ -n "$user" ]] && command -v setpriv >/dev/null 2>&1; then
  g="${group:-$user}"
  exec setpriv --reuid="$user" --regid="$g" --groups="$g" -- "${cmd[@]}"
fi
exec "${cmd[@]}"
EOF

cat > /stubs/bin/journalctl <<'EOF'
#!/bin/bash
# Emit a stable status line so installer summary/status can parse event=status.
unit=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u) unit="$2"; shift 2 ;;
    *) shift ;;
  esac
done
unit="${unit%.service}"
echo "event=status service=${unit:-unknown} sent=1 dropped=0 reconnects=0"
exit 0
EOF

chmod 0755 /stubs/bin/systemctl /stubs/bin/systemd-run /stubs/bin/journalctl
export PATH="/stubs/bin:${PATH}"
echo "mock systemd installed on PATH"
