#!/usr/bin/env bash
# Fake-root coverage for packaging/install-video.sh (no real Pi / apt / systemctl).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT_DIR}/packaging/install-video.sh"
TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
WORKDIR="$(mktemp -d "${TMP_BASE}/install-video-test.XXXXXX")"
cleanup() { rm -rf "${WORKDIR}"; }
trap cleanup EXIT

FAKE="${WORKDIR}/root"
BIN_DIR="${WORKDIR}/bin"
mkdir -p "${BIN_DIR}" "${FAKE}/usr/bin" "${FAKE}/usr/lib/systemd/system" \
  "${FAKE}/etc/mavlink-device-agent/certs"

# Stub systemctl on PATH (should not be required for --root, but catch accidental calls).
cat > "${BIN_DIR}/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl stub called: $*" >&2
exit 1
EOF
chmod 0755 "${BIN_DIR}/systemctl"
export PATH="${BIN_DIR}:${PATH}"

# Unit only under usr/lib (reproduces the .deb layout that broke unit_user).
cat > "${FAKE}/usr/lib/systemd/system/mavlink-device-agent.service" <<'EOF'
[Service]
User=mavlink-agent
Group=mavlink-agent
EOF

cat > "${FAKE}/etc/mavlink-device-agent/agent.yaml" <<'EOF'
id: device-staging-a
router: mavlink.router.oracium.ir:8086
server_name: mavlink.router.oracium.ir
ca_file: /etc/mavlink-device-agent/certs/ca.pem
cert_file: /etc/mavlink-device-agent/certs/client.pem
key_file: /etc/mavlink-device-agent/certs/client.key
EOF

touch "${FAKE}/etc/mavlink-device-agent/certs/ca.pem" \
  "${FAKE}/etc/mavlink-device-agent/certs/client.pem" \
  "${FAKE}/etc/mavlink-device-agent/certs/client.key"
# Placeholder binary for copy during install.
printf '#!/bin/sh\necho stub\n' > "${FAKE}/usr/bin/mavlink-device-agent"
chmod 0755 "${FAKE}/usr/bin/mavlink-device-agent"
cp "${FAKE}/usr/bin/mavlink-device-agent" "${WORKDIR}/mavlink-device-agent-video"
chmod 0755 "${WORKDIR}/mavlink-device-agent-video"

# Put binary next to a copy of the install script so find_source_binary works.
STAGE="${WORKDIR}/stage"
mkdir -p "${STAGE}"
cp "${SCRIPT}" "${STAGE}/install-video.sh"
cp "${WORKDIR}/mavlink-device-agent-video" "${STAGE}/mavlink-device-agent-video"
chmod 0755 "${STAGE}/install-video.sh" "${STAGE}/mavlink-device-agent-video"

fail() { printf 'TEST FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'TEST PASS: %s\n' "$*" >&2; }

# Missing agent.yaml → clear prerequisite message, non-zero.
EMPTY="${WORKDIR}/empty"
mkdir -p "${EMPTY}"
set +e
out="$("${STAGE}/install-video.sh" --root "${EMPTY}" --check 2>&1)"
rc=$?
set -e
[[ "${rc}" -ne 0 ]] || fail "missing agent should exit non-zero"
echo "${out}" | grep -q "DM Link Connection Package" || fail "missing prerequisite message: ${out}"
pass "missing MAVLink agent message"

# --check against fake root with usr/lib unit.
set +e
out="$("${STAGE}/install-video.sh" --root "${FAKE}" --check 2>&1)"
rc=$?
set -e
[[ "${rc}" -eq 0 ]] || fail "--check failed: ${out}"
echo "${out}" | grep -q "unit user=mavlink-agent" || fail "unit user not reported: ${out}"
echo "${out}" | grep -q "latency_ms: 400" || fail "expected latency 400: ${out}"
echo "${out}" | grep -q "bitrate_bps: 1000000" || fail "expected bitrate: ${out}"
echo "${out}" | grep -q "publish:dm/device-staging-a/cam0" || fail "streamid: ${out}"
# No double-slash paths.
echo "${out}" | grep -qE '//etc/' && fail "double-slash path in output: ${out}"
pass "--check fake-root"

# Install writes config + unit with intended owner file.
"${STAGE}/install-video.sh" --root "${FAKE}" --force >/dev/null
[[ -f "${FAKE}/etc/mavlink-device-agent/video.yaml" ]] || fail "video.yaml missing"
[[ -f "${FAKE}/etc/systemd/system/mavlink-device-agent-video.service" ]] || fail "unit missing"
[[ -x "${FAKE}/usr/local/bin/mavlink-device-agent-video" ]] || fail "binary missing"
owner="$(cat "${FAKE}/etc/mavlink-device-agent/video.yaml.owner")"
[[ "${owner}" == "root:mavlink-agent" ]] || fail "owner file=${owner}"
mode="$(stat -f '%OLp' "${FAKE}/etc/mavlink-device-agent/video.yaml" 2>/dev/null \
  || stat -c '%a' "${FAKE}/etc/mavlink-device-agent/video.yaml")"
[[ "${mode}" == "640" || "${mode}" == "0640" ]] || fail "mode=${mode}"
grep -q 'latency_ms: 400' "${FAKE}/etc/mavlink-device-agent/video.yaml" || fail "latency in yaml"
grep -q 'User=mavlink-agent' "${FAKE}/etc/systemd/system/mavlink-device-agent-video.service" || fail "unit user"
grep -q 'Nice=10' "${FAKE}/etc/systemd/system/mavlink-device-agent-video.service" || fail "unit limits"
pass "install fake-root owner/mode/unit"

# Existing video.yaml without --force must fail loudly.
set +e
out="$("${STAGE}/install-video.sh" --root "${FAKE}" 2>&1)"
rc=$?
set -e
[[ "${rc}" -ne 0 ]] || fail "overwrite without --force should fail"
echo "${out}" | grep -qi "exists" || fail "overwrite message: ${out}"
pass "refuse overwrite without --force"

# Unknown arg fails loudly.
set +e
out="$("${STAGE}/install-video.sh" --root "${FAKE}" --nope 2>&1)"
rc=$?
set -e
[[ "${rc}" -ne 0 ]] || fail "unknown arg should fail"
echo "${out}" | grep -qi "unknown" || fail "unknown arg message: ${out}"
pass "unknown arg"

printf 'ALL install-video fake-root tests passed\n' >&2
