#!/usr/bin/env bash
# Runs inside Debian. Implements make test-installer cases.
set -euo pipefail

SRC=/src
WORK=/tmp/inst-test
fail() { printf 'TEST FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'TEST PASS: %s\n' "$*" >&2; }

export DEBIAN_FRONTEND=noninteractive
export MAVLINK_INSTALLER_SKIP_ARCH=1
export MAVLINK_INSTALLER_SKIP_APT=1
apt-get update -qq
apt-get install -y -qq \
  util-linux bsdutils python3 python3-yaml ca-certificates gcc unzip zip openssl \
  dpkg curl >/dev/null

# Mock systemctl/systemd-run (container has no systemd PID 1).
bash "${SRC}/packaging/test-installer/mock-systemd.sh"
export PATH="/stubs/bin:${PATH}"
HOST_ARCH="$(dpkg --print-architecture)"
case "${HOST_ARCH}" in
  amd64) NFPM_DEB=nfpm_2.41.3_amd64.deb ;;
  arm64) NFPM_DEB=nfpm_2.41.3_arm64.deb ;;
  *) fail "unsupported dpkg arch ${HOST_ARCH}" ;;
esac
curl -fsSL -o /tmp/nfpm.deb \
  "https://github.com/goreleaser/nfpm/releases/download/v2.41.3/${NFPM_DEB}"
dpkg -i /tmp/nfpm.deb
rm -f /tmp/nfpm.deb
command -v nfpm >/dev/null

rm -rf "${WORK}"
mkdir -p "${WORK}"

# --- build stub package ---
build_stub() {
  local out="$1" ver="$2"
  mkdir -p "${out}/dist" "${out}/units" "${out}/stage/installer"
  cat > "${out}/stub.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
  int i, j;
  for (i = 1; i < argc; i++) {
    if (strcmp(argv[i], "video") == 0) {
      for (j = i + 1; j < argc; j++) {
        if (strcmp(argv[j], "--check") == 0) {
          const char *mode = getenv("STUB_VIDEO_CHECK");
          if (mode && strcmp(mode, "camera_fail") == 0) {
            fprintf(stderr, "FAIL camera: no device\n");
            return 1;
          }
          if (mode && strcmp(mode, "token_fail") == 0) {
            fprintf(stderr, "FAIL token publish HTTP 503 (unavailable)\n");
            return 1;
          }
          if (mode && strcmp(mode, "gst_fail") == 0) {
            fprintf(stderr, "FAIL missing gstreamer elements: v4l2src\n");
            return 1;
          }
          if (mode && strcmp(mode, "mixed_fail") == 0) {
            fprintf(stderr, "FAIL token publish HTTP 503 (unavailable)\n");
            fprintf(stderr, "FAIL missing gstreamer elements: v4l2src\n");
            return 1;
          }
          printf("OK config\nCHECK: PASS\n");
          return 0;
        }
      }
      printf("stub: video start ok\n");
      for (;;) pause();
    }
  }
  printf("stub: agent start ok\n");
  for (;;) pause();
}
C
  gcc -O0 -o "${out}/dist/mavlink-device-agent" "${out}/stub.c"
  cat > "${out}/units/mavlink-device-agent.service" <<'EOF'
[Unit]
Description=stub agent
[Service]
Type=simple
User=mavlink-agent
Group=mavlink-agent
SupplementaryGroups=dialout
ExecStart=/usr/bin/mavlink-device-agent --config /etc/mavlink-device-agent/agent.yaml
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
  cat > "${out}/units/mavlink-device-agent-video.service" <<'EOF'
[Unit]
Description=stub video
[Service]
Type=simple
User=mavlink-agent
Group=mavlink-agent
SupplementaryGroups=dialout video
ExecStart=/usr/bin/mavlink-device-agent-video video --config /etc/mavlink-device-agent/video.yaml
Restart=always
RuntimeDirectory=mavlink-device-agent-video
RuntimeDirectoryMode=0700
Nice=10
CPUQuota=150%
MemoryMax=256M
[Install]
WantedBy=multi-user.target
EOF
  cp "${SRC}/packaging/agent.yaml.example" "${out}/agent.yaml.example"
  cp "${SRC}/packaging/scripts/postinst" "${out}/postinst"
  cp "${SRC}/packaging/scripts/prerm" "${out}/prerm"
  cp "${SRC}/packaging/scripts/postrm" "${out}/postrm"
  chmod 0755 "${out}/postinst" "${out}/prerm" "${out}/postrm"
  cat > "${out}/nfpm.yaml" <<EOF
name: mavlink-device-agent
arch: ${HOST_ARCH}
platform: linux
version: ${ver}
section: net
priority: optional
maintainer: test <test@test>
description: stub
contents:
  - src: ${out}/dist/mavlink-device-agent
    dst: /usr/bin/mavlink-device-agent
    file_info: { mode: 0755 }
  - src: /usr/bin/mavlink-device-agent
    dst: /usr/bin/mavlink-device-agent-video
    type: symlink
  - src: ${SRC}/installer/install.sh
    dst: /usr/share/mavlink-device-agent/install.sh
    file_info: { mode: 0755 }
  - src: /usr/share/mavlink-device-agent/install.sh
    dst: /usr/bin/mavlink-device-agent-setup
    type: symlink
  - src: ${out}/units/mavlink-device-agent.service
    dst: /lib/systemd/system/mavlink-device-agent.service
    file_info: { mode: 0644 }
  - src: ${out}/units/mavlink-device-agent-video.service
    dst: /lib/systemd/system/mavlink-device-agent-video.service
    file_info: { mode: 0644 }
  - src: ${out}/agent.yaml.example
    dst: /usr/share/mavlink-device-agent/agent.yaml.example
    file_info: { mode: 0644 }
  - src: ${out}/agent.yaml.example
    dst: /etc/mavlink-device-agent/agent.yaml
    type: config|noreplace
    file_info: { mode: 0640 }
  - dst: /etc/mavlink-device-agent/certs
    type: dir
    file_info: { mode: 0750 }
scripts:
  postinstall: ${out}/postinst
  preremove: ${out}/prerm
  postremove: ${out}/postrm
EOF
  (cd "${out}" && VERSION="${ver}" nfpm package -f nfpm.yaml -p deb -t .)
  local deb
  deb="$(ls "${out}"/mavlink-device-agent_"${ver}"_"${HOST_ARCH}".deb)"
  # Software zip always uses the Pi filename (_arm64.deb) expected by packaging docs.
  cp -f "${deb}" "${out}/stage/mavlink-device-agent_${ver}_arm64.deb"
  cp -f "${SRC}/installer/install.sh" "${out}/stage/installer/install.sh"
  chmod 0755 "${out}/stage/installer/install.sh"
  printf '%s\n' "${ver}" > "${out}/stage/installer/VERSION"
  (cd "${out}/stage" && zip -X -r "${out}/mavlink-device-agent-${ver}.zip" \
    "mavlink-device-agent_${ver}_arm64.deb" installer/install.sh installer/VERSION)
  sha256sum "${out}/mavlink-device-agent-${ver}.zip" | awk '{print $1}' > "${out}/checksum.sha256"
}

gen_pkg_dir() {
  local dest="$1" cn="$2"
  mkdir -p "${dest}"
  bash "${SRC}/packaging/test-installer/gen-certs.sh" "${cn}" "${dest}"
  cat > "${dest}/agent.yaml" <<EOF
router: router.example:8086
server_name: router.example
ca_file: /etc/mavlink-device-agent/certs/ca.pem
cert_file: /etc/mavlink-device-agent/certs/client.pem
key_file: /etc/mavlink-device-agent/certs/client.key
id: ${cn}
link:
  mode: serial
  device: /dev/ttyACM0
  baud: 115200
identifier: 1
EOF
  cat > "${dest}/video.yaml" <<EOF
video:
    enabled: true
    camera:
        device: auto
        width: 1280
        height: 720
        fps: 30
    encoder:
        bitrate_bps: 1000000
        gop: 20
    srt:
        address: router.example:8890
        streamid: publish:dm/${cn}/cam0
        latency_ms: 400
        peer_idle_timeout: 5s
        passphrase: ""
        queue_ms: 500
    auth:
        mode: token
        token_url: https://router.example:8443/v1/token
        server_name: router.example
        ca_file: /etc/mavlink-device-agent/certs/ca.pem
        cert_file: /etc/mavlink-device-agent/certs/client.pem
        key_file: /etc/mavlink-device-agent/certs/client.key
        timeout: 5s
    stall_timeout: 3s
    startup_timeout: 10s
    status_interval: 10s
EOF
  cp -f "${WORK}/pkg020/mavlink-device-agent-0.2.0.zip" "${dest}/"
  cp -f "${WORK}/pkg020/checksum.sha256" "${dest}/"
}

# Fake serial device for mavlink modes
mkdir -p /dev/serial/by-id
rm -f /dev/ttyACM0
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00

# Groups
groupadd -f dialout
groupadd -f video

build_stub "${WORK}/pkg020" "0.2.0"
build_stub "${WORK}/pkg011" "0.1.1"

INSTALL="${WORK}/install.sh"
cp -f "${SRC}/installer/install.sh" "${INSTALL}"
chmod 0755 "${INSTALL}"

assert_owner_mode() {
  local f="$1" want_owner="$2" want_mode="$3"
  local got
  got="$(stat -c '%U:%G %a' "${f}")"
  [[ "${got}" == "${want_owner} ${want_mode}" ]] || fail "$f owner/mode got=${got} want=${want_owner} ${want_mode}"
}

tree_checksum() {
  (cd / && find etc/mavlink-device-agent usr/bin/mavlink-device-agent \
    usr/bin/mavlink-device-agent-video usr/local/bin/mavlink-device-agent-video \
    lib/systemd/system/mavlink-device-agent.service \
    lib/systemd/system/mavlink-device-agent-video.service \
    etc/systemd/system/mavlink-device-agent-video.service \
    -type f 2>/dev/null | sort | xargs sha256sum 2>/dev/null || true)
}

mock_unit_state() {
  (cd /var/lib/mavlink-mock-systemd && find . -type f 2>/dev/null | sort | xargs sha256sum 2>/dev/null || true)
}

assert_active_units_unchanged() {
  local before_active="$1"
  local after_active
  after_active="$(mock_unit_state)"
  [[ "${before_active}" == "${after_active}" ]] || fail "mock unit state changed"
}

assert_not_in_video_group() {
  if id -nG mavlink-agent 2>/dev/null | tr ' ' '\n' | grep -qx video; then
    fail "mavlink-agent must not be in group video"
  fi
}

# ---------- Case 1: clean × three modes ----------
for mode in mavlink camera all; do
  dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
  rm -rf /etc/mavlink-device-agent /usr/local/bin/mavlink-device-agent-video
  rm -f /etc/systemd/system/mavlink-device-agent-video.service
  systemctl daemon-reload >/dev/null 2>&1 || true
  pkg="${WORK}/clean-${mode}"
  gen_pkg_dir "${pkg}" "device-clean-${mode}"
  # camera-only: no serial needed — remove serial devices mid-flight for camera
  if [[ "${mode}" == "camera" ]]; then
    rm -f /dev/serial/by-id/usb-TEST-if00 /dev/ttyACM0
  else
    touch /dev/ttyACM0
    ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
  fi
  STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install "${mode}" --yes
  assert_owner_mode /etc/mavlink-device-agent/agent.yaml root:mavlink-agent 640
  assert_owner_mode /etc/mavlink-device-agent/certs/client.key root:mavlink-agent 640
  case "${mode}" in
    mavlink)
      systemctl is-enabled --quiet mavlink-device-agent.service || fail "agent not enabled"
      if systemctl is-enabled --quiet mavlink-device-agent-video.service 2>/dev/null; then
        fail "video should not be enabled"
      fi
      [[ ! -f /etc/mavlink-device-agent/video.yaml ]] || fail "video.yaml should not exist for mavlink-only"
      ;;
    camera)
      systemctl is-enabled --quiet mavlink-device-agent-video.service || fail "video not enabled"
      if systemctl is-enabled --quiet mavlink-device-agent.service 2>/dev/null; then
        fail "agent must not be enabled for camera-only"
      fi
      [[ -f /etc/mavlink-device-agent/video.yaml ]] || fail "video.yaml missing"
      ;;
    all)
      systemctl is-enabled --quiet mavlink-device-agent.service || fail "agent not enabled"
      systemctl is-enabled --quiet mavlink-device-agent-video.service || fail "video not enabled"
      ;;
  esac
  if [[ "${mode}" == "camera" || "${mode}" == "all" ]]; then
    [[ -L /usr/bin/mavlink-device-agent-video ]] || fail "video path must be a symlink"
    target="$(readlink -f /usr/bin/mavlink-device-agent-video)"
    [[ "${target}" == /usr/bin/mavlink-device-agent ]] || fail "video symlink target got=${target}"
    [[ -x /usr/bin/mavlink-device-agent-video ]] || fail "video symlink not executable"
  fi
  assert_not_in_video_group
  pass "case1 clean ${mode}"
done

# ---------- Case 2: camera-only no serial (already covered); reinforce ----------
rm -f /dev/serial/by-id/* /dev/ttyACM0 /dev/ttyUSB0 2>/dev/null || true
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/cam-noserial"
gen_pkg_dir "${pkg}" "device-cam-only"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install camera --yes
! systemctl is-enabled --quiet mavlink-device-agent.service || fail "agent enabled on camera-only"
pass "case2 camera-only without serial"

# ---------- Case 3: replace old layout after YES ----------
# Restore serial device (removed by camera-only cases).
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
# Install old 0.1.1 stub deb
dpkg -i "${WORK}/pkg011/mavlink-device-agent_0.1.1_${HOST_ARCH}.deb"
mkdir -p /etc/mavlink-device-agent/certs /usr/local/bin /etc/systemd/system
echo old > /usr/local/bin/mavlink-device-agent-video
chmod 0755 /usr/local/bin/mavlink-device-agent-video
cat > /etc/systemd/system/mavlink-device-agent-video.service <<'EOF'
[Service]
ExecStart=/usr/local/bin/mavlink-device-agent-video video --config /etc/mavlink-device-agent/video.yaml
User=mavlink-agent
EOF
systemctl daemon-reload
# Make legacy binary "running" via background sleep holding it open is hard; use a long-running stub copy
cp /usr/bin/mavlink-device-agent-video /usr/local/bin/mavlink-device-agent-video
/usr/local/bin/mavlink-device-agent-video video &
LEGACY_PID=$!
sleep 0.2
pkg="${WORK}/replace"
gen_pkg_dir "${pkg}" "device-replace"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes
kill "${LEGACY_PID}" 2>/dev/null || true
[[ ! -e /usr/local/bin/mavlink-device-agent-video ]] || fail "legacy bin remains"
[[ ! -e /etc/systemd/system/mavlink-device-agent-video.service ]] || fail "legacy unit remains"
[[ -x /usr/bin/mavlink-device-agent-video ]] || fail "new video bin missing"
pass "case3 replace old layout"

# ---------- Case 4: decline prompt → unchanged ----------
before="$(tree_checksum)"
before_units="$(mock_unit_state)"
systemctl is-active --quiet mavlink-device-agent.service || fail "case4 expects active agent"
pkg="${WORK}/decline"
gen_pkg_dir "${pkg}" "device-decline"
# Need a TTY so the installer reads YES/decline (non-tty requires --yes).
set +e
printf 'no\n' | script -q -c "${INSTALL} --package-dir ${pkg} --install mavlink" /dev/null
ec=$?
set -e
[[ "${ec}" -eq 0 ]] || fail "decline should exit 0, got ${ec}"
after="$(tree_checksum)"
[[ "${before}" == "${after}" ]] || fail "tree changed after decline"
assert_active_units_unchanged "${before_units}"
systemctl is-active --quiet mavlink-device-agent.service || fail "agent not active after decline"
pass "case4 decline unchanged"

# ---------- Case 5: preflight failures leave install running ----------
# cert/key mismatch
pkg="${WORK}/badcert"
gen_pkg_dir "${pkg}" "device-badcert"
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=other" \
  -keyout "${pkg}/other.key" -out "${pkg}/other.csr" >/dev/null 2>&1
mv "${pkg}/other.key" "${pkg}/client.key"
rm -f "${pkg}/other.csr"
before="$(tree_checksum)"
before_units="$(mock_unit_state)"
systemctl is-active --quiet mavlink-device-agent.service || systemctl start mavlink-device-agent.service || true
set +e
"${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
ec=$?
set -e
[[ "${ec}" -ne 0 ]] || fail "mismatch should fail"
after="$(tree_checksum)"
[[ "${before}" == "${after}" ]] || fail "tree changed on cert mismatch"
assert_active_units_unchanged "${before_units}"
systemctl is-active --quiet mavlink-device-agent.service || fail "agent not active after cert mismatch"
# CN != id
pkg="${WORK}/badcn"
gen_pkg_dir "${pkg}" "device-yaml-id"
# regenerate cert with different CN
bash "${SRC}/packaging/test-installer/gen-certs.sh" "other-cn" "${pkg}"
before="$(tree_checksum)"
before_units="$(mock_unit_state)"
set +e
"${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
ec=$?
set -e
[[ "${ec}" -ne 0 ]] || fail "CN mismatch should fail"
after="$(tree_checksum)"
[[ "${before}" == "${after}" ]] || fail "tree changed on CN mismatch"
assert_active_units_unchanged "${before_units}"
systemctl is-active --quiet mavlink-device-agent.service || fail "agent not active after CN mismatch"
# corrupt zip
pkg="${WORK}/badzip"
gen_pkg_dir "${pkg}" "device-badzip"
echo not-a-zip > "${pkg}/mavlink-device-agent-0.2.0.zip"
printf 'a%.0s' {1..64} > "${pkg}/checksum.sha256"  # will fail checksum or unzip
# fix checksum to match corrupt file so unzip fails instead
sha256sum "${pkg}/mavlink-device-agent-0.2.0.zip" | awk '{print $1}' > "${pkg}/checksum.sha256"
before="$(tree_checksum)"
before_units="$(mock_unit_state)"
set +e
"${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
ec=$?
set -e
[[ "${ec}" -ne 0 ]] || fail "corrupt zip should fail"
after="$(tree_checksum)"
[[ "${before}" == "${after}" ]] || fail "tree changed on corrupt zip"
assert_active_units_unchanged "${before_units}"
systemctl is-active --quiet mavlink-device-agent.service || fail "agent not active after corrupt zip"
pass "case5 preflight failures leave install"

# ---------- Case 6: db/disk mismatch ----------
rm -f /lib/systemd/system/mavlink-device-agent.service \
  /lib/systemd/system/mavlink-device-agent-video.service
systemctl daemon-reload || true
"${INSTALL}" --remove --yes
pass "case6 remove with missing unit files"
pkg="${WORK}/mismatch-reinstall"
gen_pkg_dir "${pkg}" "device-mismatch"
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
pass "case6 reinstall after mismatch"

# ---------- Case 7: remove everything + idempotent ----------
"${INSTALL}" --remove --yes
[[ ! -e /etc/mavlink-device-agent ]] || fail "INSTALL_ROOT remains"
[[ ! -e /usr/bin/mavlink-device-agent ]] || fail "agent bin remains"
"${INSTALL}" --remove --yes
pass "case7 remove idempotent"

# ---------- Case 8: reinstall while video binary executing ----------
pkg="${WORK}/busy"
gen_pkg_dir "${pkg}" "device-busy"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install camera --yes
/usr/bin/mavlink-device-agent-video video &
BUSY_PID=$!
sleep 0.2
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install camera --yes
kill "${BUSY_PID}" 2>/dev/null || true
wait "${BUSY_PID}" 2>/dev/null || true
[[ -x /usr/bin/mavlink-device-agent-video ]] || fail "video bin missing after busy reinstall"
pass "case8 ETXTBSY reinstall"

# ---------- Case 9: stdin closed never blocks ----------
pkg="${WORK}/nontty"
gen_pkg_dir "${pkg}" "device-nontty"
# existing install from case 8
before="$(tree_checksum)"
before_units="$(mock_unit_state)"
systemctl is-active --quiet mavlink-device-agent-video.service || fail "case9 expects active video"
set +e
"${INSTALL}" --package-dir "${pkg}" --install mavlink </dev/null
ec=$?
set -e
[[ "${ec}" -ne 0 ]] || fail "should fail without --yes when stdin closed"
after="$(tree_checksum)"
[[ "${before}" == "${after}" ]] || fail "tree changed on nontty decline"
assert_active_units_unchanged "${before_units}"
systemctl is-active --quiet mavlink-device-agent-video.service || fail "video not active after nontty"
pass "case9 nontty no block"

# ---------- Case 10: missing camera warn; token fail exit 2 ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/nocam"
gen_pkg_dir "${pkg}" "device-nocam"
set +e
STUB_VIDEO_CHECK=camera_fail "${INSTALL}" --package-dir "${pkg}" --install camera --yes
ec=$?
set -e
[[ "${ec}" -eq 0 ]] || fail "camera_fail should warn and succeed (exit 0), got ${ec}"
pass "case10 camera warning"

dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/notoken"
gen_pkg_dir "${pkg}" "device-notoken"
set +e
STUB_VIDEO_CHECK=token_fail "${INSTALL}" --package-dir "${pkg}" --install camera --yes >"${WORK}/token.out" 2>&1
ec=$?
set -e
[[ "${ec}" -eq 2 ]] || fail "token_fail should exit 2, got ${ec}"
grep -q 'NOT VERIFIED' "${WORK}/token.out" || fail "missing NOT VERIFIED block"
pass "case10 token NOT VERIFIED"

# ---------- Case 11: camera needs the package's video.yaml ----------
# A package without video.yaml (video disabled in Management) must refuse a
# camera install before touching the existing installation, and still allow
# MAVLink only.
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
pkg="${WORK}/novideo"
gen_pkg_dir "${pkg}" "device-novideo"
rm -f "${pkg}/video.yaml"
before="$(tree_checksum)"
set +e
"${INSTALL}" --package-dir "${pkg}" --install camera --yes >"${WORK}/novideo.out" 2>&1
ec=$?
set -e
[[ "${ec}" -eq 1 ]] || fail "case11: camera install without video.yaml should exit 1, got ${ec}"
grep -q 'has no video.yaml' "${WORK}/novideo.out" || fail "case11: missing explanation"
after="$(tree_checksum)"
[[ "${before}" == "${after}" ]] || fail "case11: existing install changed"
if grep -q 'TRANSITIONAL' "${SRC}/installer/install.sh"; then
  fail "case11: installer still contains the transitional derived config"
fi
"${INSTALL}" --package-dir "${pkg}" --install mavlink --yes >/dev/null 2>&1 \
  || fail "case11: MAVLink-only install must work without video.yaml"
[[ ! -f /etc/mavlink-device-agent/video.yaml ]] || fail "case11: video.yaml must not exist after MAVLink-only"
pass "case11 camera refused without video.yaml"

dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/supplied"
gen_pkg_dir "${pkg}" "device-supplied"
cat > "${pkg}/video.yaml" <<'EOF'
# supplied
video:
  enabled: true
  camera: { device: auto, width: 640, height: 480, fps: 15 }
  encoder: { bitrate_bps: 424242, gop: 10 }
  srt: { address: "h:1", streamid: "publish:dm/device-supplied/cam0", latency_ms: 100, peer_idle_timeout: 5s, passphrase: "", queue_ms: 500 }
  auth:
    mode: token
    token_url: "https://h:8443/v1/token"
    server_name: h
    ca_file: /etc/mavlink-device-agent/certs/ca.pem
    cert_file: /etc/mavlink-device-agent/certs/client.pem
    key_file: /etc/mavlink-device-agent/certs/client.key
    timeout: 5s
  stall_timeout: 3s
  startup_timeout: 10s
  status_interval: 10s
EOF
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install camera --yes
grep -q 'bitrate_bps: 424242' /etc/mavlink-device-agent/video.yaml || fail "supplied yaml not used"
grep -q 'supplied' /etc/mavlink-device-agent/video.yaml || fail "supplied marker missing"
assert_owner_mode /etc/mavlink-device-agent/video.yaml root:mavlink-agent 640
pass "case11 package video.yaml installed unchanged"

# ---------- Management-compat: zip has one top-level .deb ----------
unzip -Z1 "${WORK}/pkg020/mavlink-device-agent-0.2.0.zip" | grep -E '\.deb$' | grep -v '/' >/dev/null \
  || fail "compat: top-level deb missing"
deb_n="$(unzip -Z1 "${WORK}/pkg020/mavlink-device-agent-0.2.0.zip" | grep -c '\.deb$' || true)"
[[ "${deb_n}" -eq 1 ]] || fail "compat: expected one deb"
pass "management zip layout compat"

# ---------- Case 12: apt failure before removal leaves install intact ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
pkg="${WORK}/apt-base"
gen_pkg_dir "${pkg}" "device-apt-base"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install camera --yes
systemctl is-active --quiet mavlink-device-agent-video.service || fail "apt-base video not active"
before="$(tree_checksum)"
before_units="$(mock_unit_state)"
mkdir -p /stubs/failapt
cat > /stubs/failapt/apt-get <<'EOF'
#!/bin/bash
echo "stub apt-get failing" >&2
exit 1
EOF
chmod 0755 /stubs/failapt/apt-get
pkg="${WORK}/apt-fail"
gen_pkg_dir "${pkg}" "device-apt-fail"
set +e
env -u MAVLINK_INSTALLER_SKIP_APT PATH="/stubs/failapt:/stubs/bin:${PATH}" \
  "${INSTALL}" --package-dir "${pkg}" --install camera --yes >"${WORK}/apt-fail.out" 2>&1
ec=$?
set -e
[[ "${ec}" -ne 0 ]] || fail "apt failure should fail install"
after="$(tree_checksum)"
[[ "${before}" == "${after}" ]] || fail "tree changed after apt failure"
assert_active_units_unchanged "${before_units}"
systemctl is-active --quiet mavlink-device-agent-video.service || fail "old install not active after apt fail"
grep -q 'left untouched' "${WORK}/apt-fail.out" || fail "apt fail should say left untouched"
pass "case12 apt failure before removal"

# ---------- Case 13: mixed check failures are fatal (not exit 2) ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/mixed"
gen_pkg_dir "${pkg}" "device-mixed"
set +e
STUB_VIDEO_CHECK=mixed_fail "${INSTALL}" --package-dir "${pkg}" --install camera --yes >"${WORK}/mixed.out" 2>&1
ec=$?
set -e
[[ "${ec}" -eq 1 ]] || fail "mixed_fail should exit 1 (fatal), got ${ec}"
grep -q 'NO WORKING INSTALLATION' "${WORK}/mixed.out" || fail "mixed_fail should print no-working block"
pass "case13 mixed check failures fatal"

# ---------- Case 14: dpkg failure after removal prints no-working block ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/dpkg-ok"
gen_pkg_dir "${pkg}" "device-dpkg-ok"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
pkg="${WORK}/dpkg-fail"
gen_pkg_dir "${pkg}" "device-dpkg-fail"
mkdir -p /stubs/faildpkg
# Wrap real dpkg: fail only on -i
real_dpkg="$(command -v dpkg)"
cat > /stubs/faildpkg/dpkg <<EOF
#!/bin/bash
if [[ "\${1:-}" == "-i" ]]; then
  echo "stub dpkg -i failing" >&2
  exit 1
fi
exec "${real_dpkg}" "\$@"
EOF
chmod 0755 /stubs/faildpkg/dpkg
set +e
PATH="/stubs/faildpkg:/stubs/bin:${PATH}" \
  "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes >"${WORK}/dpkg-fail.out" 2>&1
ec=$?
set -e
[[ "${ec}" -ne 0 ]] || fail "dpkg -i failure should fail"
grep -q 'NO WORKING INSTALLATION' "${WORK}/dpkg-fail.out" || fail "missing NO WORKING INSTALLATION block"
pass "case14 failure after removal message"

# ---------- Case 15: udp config without serial ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
rm -f /dev/serial/by-id/* /dev/ttyACM0 /dev/ttyUSB0 2>/dev/null || true
pkg="${WORK}/udp"
gen_pkg_dir "${pkg}" "device-udp"
cat > "${pkg}/agent.yaml" <<'EOF'
router: router.example:8086
server_name: router.example
ca_file: /etc/mavlink-device-agent/certs/ca.pem
cert_file: /etc/mavlink-device-agent/certs/client.pem
key_file: /etc/mavlink-device-agent/certs/client.key
id: device-udp
link:
  mode: udp
  address: 127.0.0.1:14550
  udp_mode: server
identifier: 1
EOF
bash "${SRC}/packaging/test-installer/gen-certs.sh" "device-udp" "${pkg}"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
grep -q 'mode: udp' /etc/mavlink-device-agent/agent.yaml || fail "udp mode rewritten away"
grep -q '127.0.0.1:14550' /etc/mavlink-device-agent/agent.yaml || fail "udp address lost"
assert_not_in_video_group
pass "case15 udp without serial"

# ---------- Case 16: restart without flight controller still restarts camera ----------
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/restart-both"
gen_pkg_dir "${pkg}" "device-restart"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes
rm -f /dev/serial/by-id/* /dev/ttyACM0 /dev/ttyUSB0 2>/dev/null || true
before_pid="$(cat /var/lib/mavlink-mock-systemd/active/mavlink-device-agent-video.service.pid 2>/dev/null || true)"
set +e
printf '6\n9\n' | script -q -c "${INSTALL}" /dev/null >"${WORK}/restart.out" 2>&1
set -e
systemctl is-active --quiet mavlink-device-agent-video.service || fail "camera not active after restart without FC"
after_pid="$(cat /var/lib/mavlink-mock-systemd/active/mavlink-device-agent-video.service.pid 2>/dev/null || true)"
[[ -n "${after_pid}" ]] || fail "camera pid missing after restart"
[[ "${before_pid}" != "${after_pid}" ]] || fail "camera was not restarted (pid unchanged)"
pass "case16 restart camera without flight controller"

# ---------- Case 17: --check changes nothing ----------
for state in with without; do
  dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
  rm -rf /etc/mavlink-device-agent
  mkdir -p /dev/serial/by-id
  touch /dev/ttyACM0
  ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
  pkg="${WORK}/check-${state}"
  gen_pkg_dir "${pkg}" "device-check-${state}"
  if [[ "${state}" == "with" ]]; then
    STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
  fi
  before="$(tree_checksum)"
  before_units="$(mock_unit_state)"
  STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --check
  after="$(tree_checksum)"
  [[ "${before}" == "${after}" ]] || fail "tree changed on --check (${state})"
  assert_active_units_unchanged "${before_units}"
done
pass "case17 --check no changes"

# ---------- Case 18: existing-install table shows both ids ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
pkg="${WORK}/id-old"
gen_pkg_dir "${pkg}" "device-old-id"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes
pkg="${WORK}/id-new"
gen_pkg_dir "${pkg}" "device-new-id"
set +e
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes >"${WORK}/id-diff.out" 2>&1
ec=$?
set -e
[[ "${ec}" -eq 0 ]] || fail "id replace install failed"
grep -q 'installed id' "${WORK}/id-diff.out" || fail "missing installed id row"
grep -q 'package id' "${WORK}/id-diff.out" || fail "missing package id row"
grep -q 'id mismatch' "${WORK}/id-diff.out" || fail "missing id mismatch line"
pass "case18 existing id table"

# ---------- Case 19: mavlink-agent not in video group after any mode ----------
for mode in mavlink camera all; do
  dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
  rm -rf /etc/mavlink-device-agent
  mkdir -p /dev/serial/by-id
  touch /dev/ttyACM0
  ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
  if [[ "${mode}" == "camera" ]]; then
    rm -f /dev/serial/by-id/* /dev/ttyACM0 2>/dev/null || true
  fi
  pkg="${WORK}/nogroup-${mode}"
  gen_pkg_dir "${pkg}" "device-nogroup-${mode}"
  STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install "${mode}" --yes
  assert_not_in_video_group
done
pass "case19 no video group membership"

# ---------- Case 20: symlink binary; units start; remove clears both paths ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
pkg="${WORK}/symlink"
gen_pkg_dir "${pkg}" "device-symlink"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes
[[ -L /usr/bin/mavlink-device-agent-video ]] || fail "case20: video not symlink"
[[ "$(readlink -f /usr/bin/mavlink-device-agent-video)" == /usr/bin/mavlink-device-agent ]] || fail "case20: bad symlink target"
systemctl is-active --quiet mavlink-device-agent.service || fail "case20: agent not active"
systemctl is-active --quiet mavlink-device-agent-video.service || fail "case20: video not active"
[[ -x /usr/bin/mavlink-device-agent-video ]] || fail "case20: -x failed on symlink"
"${INSTALL}" --remove --yes >"${WORK}/symlink-remove.out" 2>&1
[[ ! -e /usr/bin/mavlink-device-agent ]] || fail "case20: agent bin remains"
[[ ! -e /usr/bin/mavlink-device-agent-video ]] || fail "case20: video symlink remains"
grep -qi 'not empty so not removed' "${WORK}/symlink-remove.out" && fail "case20: dpkg not-empty warning"
pass "case20 symlink install and purge"

# ---------- Case 21: clean-install output has no remove noise ----------
dpkg --purge mavlink-device-agent >/dev/null 2>&1 || true
rm -rf /etc/mavlink-device-agent
pkg="${WORK}/clean-noise"
gen_pkg_dir "${pkg}" "device-clean-noise"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes >"${WORK}/clean-noise.out" 2>&1
grep -q 'no existing installation' "${WORK}/clean-noise.out" || fail "case21: missing no existing line"
grep -qi 'removing previous installation' "${WORK}/clean-noise.out" && fail "case21: unexpected removing line"
grep -qi 'remove complete' "${WORK}/clean-noise.out" && fail "case21: unexpected remove complete"
# Status on clean device after remove still prints the table
"${INSTALL}" --remove --yes >/dev/null 2>&1
"${INSTALL}" --status >"${WORK}/status-clean.out" 2>&1
grep -q 'COMPONENT' "${WORK}/status-clean.out" || fail "case21: status must print table"
pass "case21 clean install quiet"

# ---------- Case 22: remove output has no dpkg certs warning ----------
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
pkg="${WORK}/rm-warn"
gen_pkg_dir "${pkg}" "device-rm-warn"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes
"${INSTALL}" --remove --yes >"${WORK}/rm-warn.out" 2>&1
grep -qi 'not empty so not removed' "${WORK}/rm-warn.out" && fail "case22: dpkg not-empty warning present"
grep -qi 'not removed' "${WORK}/rm-warn.out" && fail "case22: unexpected not removed"
pass "case22 remove without dpkg warning"

# ---------- Case 23: the menu stays available as a command ----------
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
pkg="${WORK}/setup-cmd"
gen_pkg_dir "${pkg}" "device-setup-cmd"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes >"${WORK}/setup-install.out" 2>&1
[[ -L /usr/bin/mavlink-device-agent-setup ]] || fail "case23: setup command missing"
cmp -s /usr/share/mavlink-device-agent/install.sh "${SRC}/installer/install.sh" \
  || fail "case23: installed installer differs from the packaged one"
grep -q 'sudo mavlink-device-agent-setup' "${WORK}/setup-install.out" || fail "case23: summary does not mention the command"
# Works from a directory that is not a package directory.
(cd / && mavlink-device-agent-setup --status) >"${WORK}/setup-status.out" 2>&1 || fail "case23: setup --status failed"
grep -q 'installed id .*device-setup-cmd' "${WORK}/setup-status.out" || fail "case23: status via setup command"
# Removing through the command deletes the command itself and must still finish.
(cd / && mavlink-device-agent-setup --remove --yes) >"${WORK}/setup-remove.out" 2>&1 || fail "case23: remove via setup command failed"
grep -q 'remove complete' "${WORK}/setup-remove.out" || fail "case23: remove did not complete"
[[ ! -e /usr/bin/mavlink-device-agent-setup && ! -e /usr/share/mavlink-device-agent/install.sh ]] \
  || fail "case23: setup command left behind"
pass "case23 setup command"

# ---------- Case 24: "last" status line is from the running instance ----------
pkg="${WORK}/fresh-status"
gen_pkg_dir "${pkg}" "device-fresh-status"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes >/dev/null 2>&1
first="$(systemctl show -p InvocationID --value mavlink-device-agent.service)"
[[ -n "${first}" ]] || fail "case24: mock has no invocation id"
# Reinstall: the journal now also holds lines of the previous instance.
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes >"${WORK}/fresh-status.out" 2>&1
second="$(systemctl show -p InvocationID --value mavlink-device-agent.service)"
[[ -n "${second}" && "${second}" != "${first}" ]] || fail "case24: invocation id did not change on reinstall"
grep -q "unit mavlink-device-agent.service last: .*invocation=${second}" "${WORK}/fresh-status.out" \
  || fail "case24: summary does not show the running instance's line"
if grep -q "invocation=${first}" "${WORK}/fresh-status.out"; then
  fail "case24: summary shows a line of the previous instance"
fi
if grep -q 'STALE' "${WORK}/fresh-status.out"; then
  fail "case24: summary shows an unfiltered journal line"
fi
# A unit that has logged nothing since it started says so instead of showing old lines.
MOCK_JOURNAL_SILENT=1 "${INSTALL}" --status >"${WORK}/silent-status.out" 2>&1
grep -q 'last: (no log line from this start yet)' "${WORK}/silent-status.out" || fail "case24: silent unit not reported"
"${INSTALL}" --remove --yes >/dev/null 2>&1
pass "case24 status line of the running instance"

# ---------- Case 25: ModemManager is told to leave the flight controller alone ----------
RULE=/etc/udev/rules.d/78-mavlink-device-agent.rules
UDEV_LOG=/var/lib/mavlink-mock-systemd/udev-control.log
mkdir -p /dev/serial/by-id
touch /dev/ttyACM0
ln -sfn /dev/ttyACM0 /dev/serial/by-id/usb-TEST-if00
pkg="${WORK}/mm-rule"
gen_pkg_dir "${pkg}" "device-mm-rule"
rm -f "${RULE}" "${UDEV_LOG}"
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install all --yes >"${WORK}/mm-rule.out" 2>&1
[[ -f "${RULE}" ]] || fail "case25: rule not written"
[[ "$(stat -c '%U:%G %a' "${RULE}")" == "root:root 644" ]] || fail "case25: rule owner/mode"
grep -qxF 'SUBSYSTEMS=="usb", ATTRS{idVendor}=="3162", ATTRS{idProduct}=="0053", ENV{ID_MM_DEVICE_IGNORE}="1"' "${RULE}" \
  || fail "case25: rule line wrong: $(cat "${RULE}")"
grep -q -- '--reload-rules' "${UDEV_LOG}" || fail "case25: udev rules not reloaded"
[[ -z "$(find /etc/udev/rules.d -maxdepth 1 -name '.mavlink-device-agent.*')" ]] || fail "case25: temp file left behind"
# Restart re-detects the flight controller and writes the rule again.
rm -f "${RULE}"
printf '6\n9\n' | script -q -c "${INSTALL}" /dev/null >"${WORK}/mm-rule-restart.out" 2>&1 || fail "case25: restart failed"
[[ -f "${RULE}" ]] || fail "case25: rule not written on restart"
# Remove takes the rule away.
"${INSTALL}" --remove --yes >"${WORK}/mm-rule-remove.out" 2>&1
[[ ! -e "${RULE}" ]] || fail "case25: rule left after remove"
# No USB ids: the install still succeeds, says so, and writes no rule.
MOCK_UDEV_NO_IDS=1 STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install mavlink --yes >"${WORK}/mm-rule-noids.out" 2>&1 \
  || fail "case25: install without USB ids failed"
[[ ! -e "${RULE}" ]] || fail "case25: rule written without USB ids"
grep -q 'WARNING.*USB ids of .* not available' "${WORK}/mm-rule-noids.out" || fail "case25: no warning without USB ids"
"${INSTALL}" --remove --yes >/dev/null 2>&1
# Camera only: there is no flight controller to protect.
rm -f /dev/serial/by-id/usb-TEST-if00 /dev/ttyACM0
STUB_VIDEO_CHECK=ok "${INSTALL}" --package-dir "${pkg}" --install camera --yes >/dev/null 2>&1 || fail "case25: camera-only install failed"
[[ ! -e "${RULE}" ]] || fail "case25: rule written for camera-only"
"${INSTALL}" --remove --yes >/dev/null 2>&1
pass "case25 ModemManager ignore rule"

echo "ALL installer container tests passed" >&2
