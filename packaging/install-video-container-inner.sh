#!/usr/bin/env bash
# Runs inside Debian (Raspberry Pi OS–like). Invoked only by install-video-container-test.sh.
set -euo pipefail

fail() { printf 'CONTAINER TEST FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'CONTAINER TEST PASS: %s\n' "$*" >&2; }

apt-get update -qq
apt-get install -y -qq util-linux python3 ca-certificates >/dev/null

# Groups and unit user matching a real Pi agent install.
groupadd -f dialout
groupadd -f video
groupadd -f mavlink-agent
useradd -m -g mavlink-agent -G dialout,video -s /bin/bash mavlink-agent

mkdir -p /etc/mavlink-device-agent/certs \
  /usr/lib/systemd/system \
  /usr/local/bin \
  /stubs/bin \
  /run

# MAVLink agent unit (deb layout under usr/lib).
cat > /usr/lib/systemd/system/mavlink-device-agent.service <<'EOF'
[Service]
User=mavlink-agent
Group=mavlink-agent
EOF

# Certs owned like a working install: readable by unit group.
for f in ca.pem client.pem client.key; do
  printf 'dummy-%s\n' "$f" > "/etc/mavlink-device-agent/certs/${f}"
  chown root:mavlink-agent "/etc/mavlink-device-agent/certs/${f}"
  chmod 0640 "/etc/mavlink-device-agent/certs/${f}"
done

cat > /etc/mavlink-device-agent/agent.yaml <<'EOF'
id: device-staging-a
router: mavlink.router.oracium.ir:8086
server_name: mavlink.router.oracium.ir
ca_file: /etc/mavlink-device-agent/certs/ca.pem
cert_file: /etc/mavlink-device-agent/certs/client.pem
key_file: /etc/mavlink-device-agent/certs/client.key
EOF
chown root:mavlink-agent /etc/mavlink-device-agent/agent.yaml
chmod 0640 /etc/mavlink-device-agent/agent.yaml

# Fake camera: group video, mode 0660 (unit SupplementaryGroups includes video).
# Regular file is enough for test -r; matches the permission model.
rm -f /dev/video0
touch /dev/video0
chown root:video /dev/video0
chmod 0660 /dev/video0

# Stub binary: fails unless the calling identity can read --config, certs, camera.
cat > /usr/local/bin/mavlink-device-agent-video <<'PY'
#!/usr/bin/env python3
import os
import sys

def die(msg: str) -> None:
    print(f"stub FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

def main() -> None:
    if len(sys.argv) < 2 or sys.argv[1] != "video":
        die(f"unexpected argv: {sys.argv}")
    if "--check" not in sys.argv:
        # Non-check path unused in this test.
        print("stub: video start ok")
        return
    cfg = None
    if "--config" in sys.argv:
        i = sys.argv.index("--config")
        if i + 1 >= len(sys.argv):
            die("missing --config path")
        cfg = sys.argv[i + 1]
    if not cfg:
        die("no --config")
    for path in (cfg,):
        if not os.access(path, os.R_OK):
            die(f"cannot read config {path}")
    # Parse cert paths from the generated yaml (flat keys under auth:).
    ca = cert = key = None
    for line in open(cfg, encoding="utf-8"):
        line = line.split("#", 1)[0].rstrip()
        if ":" not in line:
            continue
        k, _, v = line.partition(":")
        k, v = k.strip(), v.strip().strip('"').strip("'")
        if k == "ca_file":
            ca = v
        elif k == "cert_file":
            cert = v
        elif k == "key_file":
            key = v
    for label, path in (("ca", ca), ("cert", cert), ("key", key)):
        if not path:
            die(f"missing {label} in config")
        if not os.access(path, os.R_OK):
            die(f"cannot read {label} {path}")
    cam = "/dev/video0"
    if not os.access(cam, os.R_OK):
        die(f"cannot read camera {cam}")
    # Prove RuntimeDirectory was provided when using systemd-run/setpriv path.
    rd = os.environ.get("RUNTIME_DIRECTORY", "")
    if rd and not os.path.isdir(rd):
        die(f"RUNTIME_DIRECTORY missing or not a dir: {rd!r}")
    print("stub: video --check OK (config+certs+camera readable)")
    sys.exit(0)

if __name__ == "__main__":
    main()
PY
chmod 0755 /usr/local/bin/mavlink-device-agent-video
# Also next to the install script copy (find_source_binary prefers SCRIPT_DIR).
mkdir -p /opt/video-pack
cp /usr/local/bin/mavlink-device-agent-video /opt/video-pack/
cp /src/packaging/install-video.sh /opt/video-pack/
cp /src/packaging/mavlink-device-agent-video.service /opt/video-pack/
chmod 0755 /opt/video-pack/install-video.sh /opt/video-pack/mavlink-device-agent-video

# --- stubs: systemctl / journalctl / apt (avoid real package pulls) ---
cat > /stubs/bin/dpkg <<'EOF'
#!/bin/sh
# Pretend gstreamer packages are installed so ensure_packages is a no-op.
exit 0
EOF
cat > /stubs/bin/apt-get <<'EOF'
#!/bin/sh
echo "apt-get stub: $*" >&2
exit 0
EOF

# systemd-run stub: honour User/Group/SupplementaryGroups/RuntimeDirectory via setpriv.
cat > /stubs/bin/systemd-run <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
user=""; group=""; supp=""; runtime=""
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --quiet|--wait|--pipe|--collect) shift ;;
    -p)
      prop="$2"; shift 2
      case "$prop" in
        User=*) user="${prop#User=}" ;;
        Group=*) group="${prop#Group=}" ;;
        SupplementaryGroups=*) supp="${prop#SupplementaryGroups=}" ;;
        RuntimeDirectory=*) runtime="${prop#RuntimeDirectory=}" ;;
        RuntimeDirectoryMode=*) ;;
        *) ;;
      esac
      ;;
    --) shift; args+=("$@"); break ;;
    *) args+=("$1"); shift ;;
  esac
done
[[ -n "$user" && -n "$group" ]] || { echo "systemd-run stub: missing User/Group" >&2; exit 1; }
runtime_path="/run/${runtime:-mavlink-device-agent-video-check}"
mkdir -p "${runtime_path}"
chown "${user}:${group}" "${runtime_path}"
chmod 0700 "${runtime_path}"
groups_csv="$(printf '%s' "${supp}" | tr -s '[:space:]' ',' | sed 's/^,//;s/,$//')"
exec setpriv --reuid="${user}" --regid="${group}" \
  --groups="${groups_csv}" \
  -- env "RUNTIME_DIRECTORY=${runtime_path}" "${args[@]}"
EOF

cat > /stubs/bin/systemctl <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"
case "$cmd" in
  cat)
    # systemctl cat mavlink-device-agent
    if [[ "${2:-}" == "mavlink-device-agent" ]]; then
      cat /usr/lib/systemd/system/mavlink-device-agent.service
      exit 0
    fi
    exit 1
    ;;
  is-active)
    shift
    unit=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --quiet|-q) shift ;;
        *) unit="$1"; shift ;;
      esac
    done
    if [[ "$unit" == "mavlink-device-agent" || "$unit" == "mavlink-device-agent.service" ]]; then
      echo active
      exit 0
    fi
    if [[ "$unit" == "mavlink-device-agent-video" || "$unit" == "mavlink-device-agent-video.service" ]]; then
      if [[ -f /run/mavlink-device-agent-video.active ]]; then
        echo active
        exit 0
      fi
      echo inactive
      exit 3
    fi
    echo inactive
    exit 3
    ;;
  daemon-reload) exit 0 ;;
  enable)
    # enable --now mavlink-device-agent-video.service
    shift
    now=0
    unit=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --now) now=1; shift ;;
        *.service|mavlink-device-agent-video) unit="$1"; shift ;;
        *) shift ;;
      esac
    done
    touch /run/mavlink-device-agent-video.enabled
    if [[ "$now" -eq 1 ]]; then
      touch /run/mavlink-device-agent-video.active
      mkdir -p /var/log
      echo "state=streaming srt_connected=true auth=token" >> /var/log/mavlink-device-agent-video.journal
    fi
    exit 0
    ;;
  disable) exit 0 ;;
  status) exit 0 ;;
  show)
    # systemctl show -p User --value mavlink-device-agent
    prop=""; value_only=0; unit=""
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -p) prop="$2"; shift 2 ;;
        --value) value_only=1; shift ;;
        *) unit="$1"; shift ;;
      esac
    done
    if [[ "$unit" == "mavlink-device-agent" || "$unit" == "mavlink-device-agent.service" ]]; then
      case "$prop" in
        User) [[ "$value_only" -eq 1 ]] && echo mavlink-agent || echo User=mavlink-agent; exit 0 ;;
        Group) [[ "$value_only" -eq 1 ]] && echo mavlink-agent || echo Group=mavlink-agent; exit 0 ;;
      esac
    fi
    exit 1
    ;;
  *)
    echo "systemctl stub: unsupported $*" >&2
    exit 1
    ;;
esac
EOF

cat > /stubs/bin/journalctl <<'EOF'
#!/bin/sh
if [ -f /var/log/mavlink-device-agent-video.journal ]; then
  cat /var/log/mavlink-device-agent-video.journal
fi
exit 0
EOF

chmod 0755 /stubs/bin/*
export PATH="/stubs/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Sanity: camera unreadable without video group; readable with unit identity.
# Use a throwaway uid path: drop all supplementary groups via a known-empty set.
if setpriv --reuid=mavlink-agent --regid=mavlink-agent --groups=mavlink-agent -- test -r /dev/video0; then
  fail "camera should NOT be readable without supplementary group video"
fi
if ! setpriv --reuid=mavlink-agent --regid=mavlink-agent --groups=dialout,video -- test -r /dev/video0; then
  fail "camera should be readable with supplementary group video"
fi
pass "camera permissions match SupplementaryGroups model"

# --- --check must pass; no false camera WARNING ---
set +e
out="$(/opt/video-pack/install-video.sh --check 2>&1)"
rc=$?
set -e
printf '%s\n' "$out" >&2
[[ "${rc}" -eq 0 ]] || fail "--check exit ${rc}"
echo "${out}" | grep -q "CHECK OK" || fail "missing CHECK OK"
echo "${out}" | grep -qi "WARNING:.*video0" && fail "false camera WARNING present"
echo "${out}" | grep -q "camera readable by unit identity" || fail "expected camera readable line"
echo "${out}" | grep -q "stub: video --check OK" || fail "stub --check did not run"
echo "${out}" | grep -q "latency_ms: 400" || fail "expected latency 400"
pass "--check with unit identity"

# --- install writes video.yaml root:mavlink-agent 0640 ---
/opt/video-pack/install-video.sh --force >/dev/null
[[ -f /etc/mavlink-device-agent/video.yaml ]] || fail "video.yaml missing"
owner="$(stat -c '%U:%G' /etc/mavlink-device-agent/video.yaml)"
mode="$(stat -c '%a' /etc/mavlink-device-agent/video.yaml)"
[[ "${owner}" == "root:mavlink-agent" ]] || fail "owner=${owner}"
[[ "${mode}" == "640" ]] || fail "mode=${mode}"
[[ -f /etc/systemd/system/mavlink-device-agent-video.service ]] || fail "unit missing"
grep -q 'SupplementaryGroups=dialout video' /etc/systemd/system/mavlink-device-agent-video.service \
  || fail "unit SupplementaryGroups"
pass "install owner/mode/unit"

# --- deliberately unreadable key → clear failure ---
chmod 000 /etc/mavlink-device-agent/certs/client.key
set +e
out="$(/opt/video-pack/install-video.sh --check 2>&1)"
rc=$?
set -e
printf '%s\n' "$out" >&2
[[ "${rc}" -ne 0 ]] || fail "unreadable key should fail --check"
echo "${out}" | grep -qi "cannot read" || fail "expected clear cannot-read message: ${out}"
pass "unreadable key fails clearly"

# restore for cleanliness
chmod 0640 /etc/mavlink-device-agent/certs/client.key
chown root:mavlink-agent /etc/mavlink-device-agent/certs/client.key

printf 'ALL container install-video tests passed\n' >&2
