#!/usr/bin/env bash
# Runs inside Debian (Raspberry Pi OS–like). Invoked only by install-video-container-test.sh.
set -euo pipefail

fail() { printf 'CONTAINER TEST FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'CONTAINER TEST PASS: %s\n' "$*" >&2; }

apt-get update -qq
apt-get install -y -qq util-linux python3 ca-certificates gcc >/dev/null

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

# Python helper for video --check (ELF wrapper execs this). Must be an ELF
# on the install path so a running process triggers ETXTBSY on naive cp.
mkdir -p /usr/local/lib
cat > /usr/local/lib/mavlink-device-agent-video.py <<'PY'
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
    if not os.access(cfg, os.R_OK):
        die(f"cannot read config {cfg}")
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
    rd = os.environ.get("RUNTIME_DIRECTORY", "")
    if rd and not os.path.isdir(rd):
        die(f"RUNTIME_DIRECTORY missing or not a dir: {rd!r}")
    print("stub: video --check OK (config+certs+camera readable)")
    sys.exit(0)

if __name__ == "__main__":
    main()
PY
chmod 0755 /usr/local/lib/mavlink-device-agent-video.py

build_stub_elf() {
  local marker="$1"
  local out="$2"
  local src
  src="$(mktemp /tmp/stubXXXXXX.c)"
  cat > "${src}" <<EOF
#include <stdio.h>
#include <string.h>
#include <unistd.h>
/* grep-friendly marker for install replace assertions */
static const char STUB_MARKER[] = "STUB_MARKER = \\"${marker}\\"";
int main(int argc, char **argv) {
  if (argc >= 2 && strcmp(argv[1], "busy") == 0) {
    printf("stub: busy %s pid=%d\\n", STUB_MARKER, (int)getpid());
    fflush(stdout);
    for (;;)
      sleep(60);
  }
  {
    char *nargv[64];
    int i, j = 0;
    nargv[j++] = "python3";
    nargv[j++] = "/usr/local/lib/mavlink-device-agent-video.py";
    for (i = 1; i < argc && j < 63; i++)
      nargv[j++] = argv[i];
    nargv[j] = NULL;
    execv("/usr/bin/python3", nargv);
    perror("execv python3");
    return 127;
  }
}
EOF
  gcc -O2 -o "${out}" "${src}"
  rm -f "${src}"
  chmod 0755 "${out}"
}

mkdir -p /opt/video-pack
build_stub_elf v1 /opt/video-pack/mavlink-device-agent-video
cp /src/packaging/install-video.sh /opt/video-pack/
cp /src/packaging/mavlink-device-agent-video.service /opt/video-pack/
chmod 0755 /opt/video-pack/install-video.sh /opt/video-pack/mavlink-device-agent-video
# Do not install /usr/local/bin yet: the clean-device case must see no video binary.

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
  restart)
    unit="${2:-}"
    if [[ "$unit" == "mavlink-device-agent-video" || "$unit" == "mavlink-device-agent-video.service" ]]; then
      touch /run/mavlink-device-agent-video.active
      mkdir -p /var/log
      echo "state=streaming srt_connected=true auth=token event=restart" >> /var/log/mavlink-device-agent-video.journal
      exit 0
    fi
    exit 1
    ;;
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

# --- clean device: no video binary installed; package under root-only 0700 ---
# MAVLink agent has no video subcommand. --check must not call it.
rm -f /usr/local/bin/mavlink-device-agent-video /tmp/mavlink-agent-invoked
cat > /usr/bin/mavlink-device-agent <<'EOF'
#!/bin/sh
echo "MAVLINK AGENT INVOKED: $*" >> /tmp/mavlink-agent-invoked
echo "open configs/local-agent.yaml: no such file or directory" >&2
exit 1
EOF
chmod 0755 /usr/bin/mavlink-device-agent
rm -rf /root/video-pack
mkdir -p /root/video-pack
cp /opt/video-pack/mavlink-device-agent-video /opt/video-pack/install-video.sh \
  /opt/video-pack/mavlink-device-agent-video.service /root/video-pack/
chmod 0700 /root /root/video-pack
chmod 0755 /root/video-pack/install-video.sh /root/video-pack/mavlink-device-agent-video
set +e
out="$(/root/video-pack/install-video.sh --check 2>&1)"
rc=$?
set -e
printf '%s\n' "$out" >&2
[[ "${rc}" -eq 0 ]] || fail "clean-device --check exit ${rc}"
echo "${out}" | grep -q "CHECK OK" || fail "clean-device missing CHECK OK"
echo "${out}" | grep -q "package directory not executable by unit identity" \
  || fail "expected copy out of root-only package dir"
echo "${out}" | grep -q '/tmp/video-check.' || fail "expected temp-dir binary path in log"
echo "${out}" | grep -q '/usr/bin/mavlink-device-agent video' && fail "ran the MAVLink agent"
[[ ! -f /tmp/mavlink-agent-invoked ]] || fail "MAVLink agent stub was invoked: $(cat /tmp/mavlink-agent-invoked)"
echo "${out}" | grep -q "stub: video --check OK" || fail "packaged video stub did not run"
pass "clean-device --check uses packaged binary from a unit-readable copy"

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
set +e
out="$(/opt/video-pack/install-video.sh --force 2>&1)"
rc=$?
set -e
printf '%s\n' "$out" >&2
[[ "${rc}" -eq 0 ]] || fail "first install exit ${rc}"
echo "${out}" | grep -q "enabling and starting" || fail "expected fresh enable --now message"
[[ -f /etc/mavlink-device-agent/video.yaml ]] || fail "video.yaml missing"
owner="$(stat -c '%U:%G' /etc/mavlink-device-agent/video.yaml)"
mode="$(stat -c '%a' /etc/mavlink-device-agent/video.yaml)"
[[ "${owner}" == "root:mavlink-agent" ]] || fail "owner=${owner}"
[[ "${mode}" == "640" ]] || fail "mode=${mode}"
[[ -f /etc/systemd/system/mavlink-device-agent-video.service ]] || fail "unit missing"
grep -q 'SupplementaryGroups=dialout video' /etc/systemd/system/mavlink-device-agent-video.service \
  || fail "unit SupplementaryGroups"
grep -a -q 'STUB_MARKER = "v1"' /usr/local/bin/mavlink-device-agent-video || fail "installed binary missing v1 marker"
pass "install owner/mode/unit"

# --- re-install while the target ELF is being executed (ETXTBSY with naive cp) ---
/usr/local/bin/mavlink-device-agent-video busy >/tmp/busy-stub.log 2>&1 &
busy_pid=$!
sleep 0.2
kill -0 "${busy_pid}" 2>/dev/null || fail "busy stub failed to start: $(cat /tmp/busy-stub.log)"
# Confirm old cp fails with Text file busy while the ELF inode is mapped PROT_EXEC.
set +e
cp_out="$(cp -a /opt/video-pack/mavlink-device-agent-video /usr/local/bin/mavlink-device-agent-video 2>&1)"
cp_rc=$?
set -e
[[ "${cp_rc}" -ne 0 ]] || fail "old cp should fail while binary is busy"
echo "${cp_out}" | grep -qiE 'text file busy|EtXTBSY|cannot create' \
  || fail "old cp error missing Text file busy: ${cp_out}"
pass "old cp fails with Text file busy while binary runs"

# New pack ELF with a different marker; install must succeed via atomic mv.
build_stub_elf v2 /opt/video-pack/mavlink-device-agent-video
set +e
out="$(/opt/video-pack/install-video.sh --force 2>&1)"
rc=$?
set -e
printf '%s\n' "$out" >&2
[[ "${rc}" -eq 0 ]] || fail "reinstall over busy binary exit ${rc}: ${out}"
echo "${out}" | grep -q "installed binary atomically" || fail "expected atomic install log"
echo "${out}" | grep -q "restarting mavlink-device-agent-video" || fail "expected restart (unit was active)"
grep -a -q 'STUB_MARKER = "v2"' /usr/local/bin/mavlink-device-agent-video || fail "new binary not in place"
# Old busy process still runs the previous inode; new path has v2.
kill "${busy_pid}" 2>/dev/null || true
wait "${busy_pid}" 2>/dev/null || true
pass "atomic reinstall over busy binary"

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
