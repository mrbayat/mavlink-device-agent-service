#!/usr/bin/env bash
# Staging install for agent video on a Pi that already has the MAVLink agent.
# Additive: does not replace /usr/bin/mavlink-device-agent or its unit.
set -euo pipefail

MODE=install
ROOT=""
SRT_PORT=8890
TOKEN_PORT=8443
BITRATE=1000000
LATENCY_MS=400
FORCE=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Same SupplementaryGroups as the unit we install (ARCHITECTURE / packaging unit).
VIDEO_SUPPLEMENTARY_GROUPS="dialout video"
VIDEO_RUNTIME_DIR_NAME="mavlink-device-agent-video"
VIDEO_CHECK_RUNTIME_DIR_NAME="mavlink-device-agent-video-check"

UNIT_USER=""
UNIT_GROUP=""
UNIT_SUPPLEMENTARY_GROUPS="${VIDEO_SUPPLEMENTARY_GROUPS}"

log() { printf '%s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: sudo ./install-video.sh [--check|--uninstall|--force] [--root DIR]
       [--srt-port N] [--token-port N] [--bitrate BPS] [--latency MS]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE=check; shift ;;
    --uninstall) MODE=uninstall; shift ;;
    --force) FORCE=1; shift ;;
    --root)
      [[ $# -ge 2 ]] || die "--root needs a directory"
      ROOT="${2%/}"
      [[ "${ROOT}" == "/" ]] && ROOT=""
      shift 2
      ;;
    --srt-port) SRT_PORT="$2"; shift 2 ;;
    --token-port) TOKEN_PORT="$2"; shift 2 ;;
    --bitrate) BITRATE="$2"; shift 2 ;;
    --latency) LATENCY_MS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

# ROOT="" means real filesystem "/". Paths never start with "//".
ETC="${ROOT}/etc/mavlink-device-agent"
AGENT_YAML="${ETC}/agent.yaml"
VIDEO_YAML="${ETC}/video.yaml"
BIN_DST="${ROOT}/usr/local/bin/mavlink-device-agent-video"
UNIT_DST="${ROOT}/etc/systemd/system/mavlink-device-agent-video.service"
MARKER="${ETC}/.video-staging-installed"
CAMERA_DEV="/dev/video0"

host_from_router() {
  local r="$1"
  printf '%s\n' "${r%%:*}"
}

require_mavlink_agent() {
  if [[ ! -f "${AGENT_YAML}" ]]; then
    die "MAVLink agent is not installed (missing ${AGENT_YAML}). Install the DM Link Connection Package first."
  fi
}

parse_agent_yaml() {
  require_mavlink_agent
  python3 - "${AGENT_YAML}" <<'PY'
import sys
path = sys.argv[1]
keys = {}
for line in open(path, encoding="utf-8"):
    line = line.split("#", 1)[0].rstrip()
    if ":" not in line or line.startswith(" ") or line.startswith("\t"):
        continue
    k, _, v = line.partition(":")
    keys[k.strip()] = v.strip().strip('"').strip("'")
need = ("id", "router", "ca_file", "cert_file", "key_file")
for k in need:
    if not keys.get(k):
        raise SystemExit(f"agent.yaml missing {k}")
print(keys["id"])
print(keys["router"])
print(keys.get("server_name") or keys["router"].split(":")[0])
print(keys["ca_file"])
print(keys["cert_file"])
print(keys["key_file"])
PY
}

# Resolve User=/Group= without calling die inside command substitutions.
# Prefers systemctl; falls back to unit files under etc, usr/lib, lib.
read_unit_key() {
  local key="$1"
  local val=""
  local f
  if [[ -z "${ROOT}" ]] && command -v systemctl >/dev/null 2>&1; then
    val="$(systemctl show -p "${key}" --value mavlink-device-agent 2>/dev/null || true)"
    val="$(printf '%s' "${val}" | tr -d '[:space:]')"
    if [[ -n "${val}" ]]; then
      printf '%s\n' "${val}"
      return 0
    fi
  fi
  for f in \
    "${ROOT}/etc/systemd/system/mavlink-device-agent.service" \
    "${ROOT}/usr/lib/systemd/system/mavlink-device-agent.service" \
    "${ROOT}/lib/systemd/system/mavlink-device-agent.service"
  do
    if [[ -f "${f}" ]]; then
      val="$(awk -F= -v k="${key}" '$1==k{print $2; exit}' "${f}" | tr -d '[:space:]')"
      if [[ -n "${val}" ]]; then
        printf '%s\n' "${val}"
        return 0
      fi
    fi
  done
  return 1
}

read_video_unit_key() {
  local key="$1"
  local val=""
  local f
  for f in \
    "${UNIT_DST}" \
    "${ROOT}/etc/systemd/system/mavlink-device-agent-video.service" \
    "${SCRIPT_DIR}/mavlink-device-agent-video.service"
  do
    if [[ -f "${f}" ]]; then
      val="$(awk -F= -v k="${key}" '$1==k{print $2; exit}' "${f}")"
      val="$(printf '%s' "${val}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      if [[ -n "${val}" ]]; then
        printf '%s\n' "${val}"
        return 0
      fi
    fi
  done
  return 1
}

resolve_unit_identity() {
  local user="" group="" supp=""
  if ! user="$(read_unit_key User)"; then
    die "cannot resolve User= for mavlink-device-agent (is the DM Link Connection Package installed?)"
  fi
  if ! group="$(read_unit_key Group)"; then
    group="${user}"
  fi
  if [[ -z "${ROOT}" ]] && ! id "${user}" >/dev/null 2>&1; then
    die "unit user ${user} does not exist"
  fi
  UNIT_USER="${user}"
  UNIT_GROUP="${group}"
  # Prefer SupplementaryGroups from the video unit we install / already wrote.
  if supp="$(read_video_unit_key SupplementaryGroups)"; then
    UNIT_SUPPLEMENTARY_GROUPS="${supp}"
  else
    UNIT_SUPPLEMENTARY_GROUPS="${VIDEO_SUPPLEMENTARY_GROUPS}"
  fi
}

# Run a command with the same User/Group/SupplementaryGroups/RuntimeDirectory
# the video unit uses. Prefer systemd-run; fall back to setpriv (fake-root / no systemd).
run_as_unit_identity() {
  local runtime_name="$1"
  shift
  if [[ -n "${ROOT}" ]]; then
    # Fake-root: no user switch; caller decides what to skip.
    "$@"
    return $?
  fi
  if command -v systemd-run >/dev/null 2>&1; then
    log "running as unit identity via systemd-run (User=${UNIT_USER} Group=${UNIT_GROUP} SupplementaryGroups=${UNIT_SUPPLEMENTARY_GROUPS} RuntimeDirectory=${runtime_name}): $*"
    systemd-run --quiet --wait --pipe --collect \
      -p "User=${UNIT_USER}" \
      -p "Group=${UNIT_GROUP}" \
      -p "SupplementaryGroups=${UNIT_SUPPLEMENTARY_GROUPS}" \
      -p "RuntimeDirectory=${runtime_name}" \
      -p "RuntimeDirectoryMode=0700" \
      -- "$@"
    return $?
  fi
  if command -v setpriv >/dev/null 2>&1; then
    local runtime_path="/run/${runtime_name}"
    mkdir -p "${runtime_path}"
    chown "${UNIT_USER}:${UNIT_GROUP}" "${runtime_path}"
    chmod 0700 "${runtime_path}"
    # setpriv --groups wants a comma-separated list.
    local groups_csv
    groups_csv="$(printf '%s' "${UNIT_SUPPLEMENTARY_GROUPS}" | tr -s '[:space:]' ',' | sed 's/^,//;s/,$//')"
    log "running as unit identity via setpriv (uid=${UNIT_USER} gid=${UNIT_GROUP} groups=${groups_csv} RUNTIME_DIRECTORY=${runtime_path}): $*"
    # --groups replaces the supplementary set (mutually exclusive with --clear-groups).
    setpriv --reuid="${UNIT_USER}" --regid="${UNIT_GROUP}" \
      --groups="${groups_csv}" \
      -- env "RUNTIME_DIRECTORY=${runtime_path}" "$@"
    return $?
  fi
  die "neither systemd-run nor setpriv available to run as unit identity"
}

unit_identity_can_read() {
  local path="$1"
  run_as_unit_identity "${VIDEO_CHECK_RUNTIME_DIR_NAME}" test -r "${path}"
}

# Creates a temp dir + video.yaml readable by the unit identity.
# Sets CHECK_TMP_DIR and CHECK_TMP_CFG in the caller (must not run in $()).
make_unit_readable_temp_config() {
  local dir cfg
  dir="$(mktemp -d "${TMPDIR:-/tmp}/video-check.XXXXXX")"
  chmod 0755 "${dir}"
  cfg="${dir}/video.yaml"
  generate_video_yaml_to "${cfg}"
  chown "root:${UNIT_GROUP}" "${cfg}"
  chmod 0640 "${cfg}"
  CHECK_TMP_DIR="${dir}"
  CHECK_TMP_CFG="${cfg}"
}

apt_pkgs=(
  gstreamer1.0-tools
  gstreamer1.0-plugins-base
  gstreamer1.0-plugins-good
  gstreamer1.0-plugins-bad
  gstreamer1.0-libav
  python3-gi
  gir1.2-gstreamer-1.0
  gir1.2-gst-plugins-base-1.0
  v4l-utils
)

ensure_packages() {
  if [[ -n "${ROOT}" ]]; then
    log "skip apt (root=${ROOT:-/})"
    return
  fi
  log "checking apt packages: ${apt_pkgs[*]}"
  local missing=()
  local p
  for p in "${apt_pkgs[@]}"; do
    if ! dpkg -s "$p" >/dev/null 2>&1; then
      missing+=("$p")
    fi
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    log "apt packages already present"
    return
  fi
  log "installing: ${missing[*]}"
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
}

generate_video_yaml_to() {
  local dest="$1"
  local id router server_name ca cert key host
  {
    read -r id
    read -r router
    read -r server_name
    read -r ca
    read -r cert
    read -r key
  } < <(parse_agent_yaml)
  host="$(host_from_router "${router}")"
  cat > "${dest}" <<EOF
# Generated by packaging/install-video.sh from agent.yaml (id/router/certs).
video:
  enabled: true
  camera:
    device: auto
    width: 1280
    height: 720
    fps: 30
  encoder:
    bitrate_bps: ${BITRATE}
    gop: 20
  srt:
    address: "${host}:${SRT_PORT}"
    streamid: "publish:dm/${id}/cam0"
    latency_ms: ${LATENCY_MS}
    peer_idle_timeout: 5s
    passphrase: ""
    queue_ms: 500
  auth:
    mode: token
    token_url: "https://${host}:${TOKEN_PORT}/v1/token"
    server_name: "${server_name}"
    ca_file: "${ca}"
    cert_file: "${cert}"
    key_file: "${key}"
    timeout: 5s
  stall_timeout: 3s
  startup_timeout: 10s
  status_interval: 10s
EOF
}

write_video_yaml() {
  if [[ -f "${VIDEO_YAML}" && "${FORCE}" -ne 1 ]]; then
    die "${VIDEO_YAML} exists (use --force to backup and overwrite)"
  fi
  if [[ -f "${VIDEO_YAML}" && "${FORCE}" -eq 1 ]]; then
    local bak
    bak="${VIDEO_YAML}.bak.$(date +%Y%m%d%H%M%S)"
    log "backup ${VIDEO_YAML} -> ${bak}"
    cp -a "${VIDEO_YAML}" "${bak}"
  fi
  mkdir -p "${ETC}"
  generate_video_yaml_to "${VIDEO_YAML}.tmp"
  mv "${VIDEO_YAML}.tmp" "${VIDEO_YAML}"
  chmod 0640 "${VIDEO_YAML}"
  # root:unit-group so the service user can read (unit runs as UNIT_USER).
  if [[ -z "${ROOT}" ]]; then
    chown "root:${UNIT_GROUP}" "${VIDEO_YAML}"
    if ! unit_identity_can_read "${VIDEO_YAML}"; then
      die "unit identity cannot read ${VIDEO_YAML} (owner/mode)"
    fi
  else
    chown "root:${UNIT_GROUP}" "${VIDEO_YAML}" 2>/dev/null || true
    printf '%s\n' "root:${UNIT_GROUP}" > "${VIDEO_YAML}.owner"
    log "intended owner root:${UNIT_GROUP} mode 0640"
  fi
  log "wrote ${VIDEO_YAML}"
}

write_unit() {
  mkdir -p "$(dirname "${UNIT_DST}")"
  local tmp
  tmp="${UNIT_DST}.tmp.$$"
  cat > "${tmp}" <<EOF
[Unit]
Description=MAVLink device agent video (SRT publish) - staging
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${UNIT_USER}
Group=${UNIT_GROUP}
SupplementaryGroups=${UNIT_SUPPLEMENTARY_GROUPS}
ExecStart=/usr/local/bin/mavlink-device-agent-video video --config /etc/mavlink-device-agent/video.yaml
Restart=always
RestartSec=2
StandardOutput=journal
StandardError=journal
RuntimeDirectory=${VIDEO_RUNTIME_DIR_NAME}
RuntimeDirectoryMode=0700
# Conservative MAVLink protection (ARCHITECTURE 5.2). Measured video use is
# ~13% of one core and ~50 MB total, so these limits must not affect normal streaming.
Nice=10
CPUQuota=150%
MemoryMax=256M
IOSchedulingClass=idle

[Install]
WantedBy=multi-user.target
EOF
  mv -f "${tmp}" "${UNIT_DST}"
  log "wrote ${UNIT_DST}"
}

# Replace dst atomically: write temp in the same directory, then mv -f.
# Never opens/truncates a running executable (avoids ETXTBSY / Text file busy).
install_binary_atomic() {
  local src="$1"
  local dst="$2"
  local dir tmp
  dir="$(dirname "${dst}")"
  mkdir -p "${dir}"
  tmp="$(mktemp "${dir}/.mavlink-device-agent-video.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -f '${tmp}'" RETURN
  cp -a "${src}" "${tmp}"
  chmod 0755 "${tmp}"
  if [[ -z "${ROOT}" ]]; then
    chown root:root "${tmp}"
  else
    chown root:root "${tmp}" 2>/dev/null || true
  fi
  mv -f "${tmp}" "${dst}"
  trap - RETURN
  log "installed binary atomically ${src} -> ${dst}"
}

unit_is_active() {
  if [[ -n "${ROOT}" ]]; then
    return 1
  fi
  systemctl is-active --quiet mavlink-device-agent-video.service 2>/dev/null
}

# Packaged video binary only. Never the installed copy and never the MAVLink agent.
find_source_binary() {
  if [[ -x "${SCRIPT_DIR}/mavlink-device-agent-video" ]]; then
    printf '%s\n' "${SCRIPT_DIR}/mavlink-device-agent-video"
    return 0
  fi
  if [[ -x "${SCRIPT_DIR}/../dist/mavlink-device-agent-video" ]]; then
    printf '%s\n' "${SCRIPT_DIR}/../dist/mavlink-device-agent-video"
    return 0
  fi
  die "video binary missing (expected ${SCRIPT_DIR}/mavlink-device-agent-video)"
}

unit_identity_can_exec() {
  local path="$1"
  run_as_unit_identity "${VIDEO_CHECK_RUNTIME_DIR_NAME}" test -x "${path}"
}

run_video_check_as_user() {
  local bin="$1"
  local cfg="$2"
  if [[ -n "${ROOT}" ]]; then
    log "skip video --check as user (root=${ROOT:-/})"
    return 0
  fi
  if [[ ! -x "${bin}" ]]; then
    die "binary not executable: ${bin}"
  fi
  if ! run_as_unit_identity "${VIDEO_CHECK_RUNTIME_DIR_NAME}" \
    "${bin}" video --check --config "${cfg}"
  then
    die "video --check failed (want token HTTP 200)"
  fi
}

wait_active_and_status() {
  local line
  local wait_i
  for wait_i in 1 2 3 4 5 6 7 8 9 10; do
    if systemctl is-active --quiet mavlink-device-agent-video.service; then
      break
    fi
    sleep 1
    : "${wait_i}"
  done
  if ! systemctl is-active --quiet mavlink-device-agent-video.service; then
    systemctl status mavlink-device-agent-video.service --no-pager || true
    die "mavlink-device-agent-video is not active"
  fi
  local attempt
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    line="$(journalctl -u mavlink-device-agent-video.service -n 50 --no-pager 2>/dev/null | grep -E 'srt_connected=' | tail -n 1 || true)"
    if [[ -n "${line}" ]]; then
      log "status: ${line}"
      if echo "${line}" | grep -q 'srt_connected=true'; then
        return 0
      fi
    fi
    sleep 1
    : "${attempt}"
  done
  journalctl -u mavlink-device-agent-video.service -n 30 --no-pager || true
  die "unit active but status line missing srt_connected=true"
}

do_uninstall() {
  log "uninstall video staging pieces only"
  if [[ -z "${ROOT}" ]]; then
    systemctl disable --now mavlink-device-agent-video.service 2>/dev/null || true
  fi
  rm -f "${UNIT_DST}" "${BIN_DST}" "${MARKER}" "${VIDEO_YAML}.owner"
  if [[ -f "${VIDEO_YAML}" ]]; then
    log "leaving ${VIDEO_YAML} in place (remove manually if desired)"
  fi
  if [[ -z "${ROOT}" ]]; then
    systemctl daemon-reload 2>/dev/null || true
  fi
  log "MAVLink agent unit/binary untouched"
}

do_check() {
  log "check mode (no install changes)"
  require_mavlink_agent
  resolve_unit_identity
  log "unit user=${UNIT_USER} group=${UNIT_GROUP} supplementary_groups=${UNIT_SUPPLEMENTARY_GROUPS}"

  if [[ -z "${ROOT}" ]]; then
    if systemctl cat mavlink-device-agent >/dev/null 2>&1; then
      local st
      st="$(systemctl is-active mavlink-device-agent 2>/dev/null || true)"
      log "mavlink-device-agent unit: ${st}"
      if [[ "${st}" != "active" ]]; then
        die "MAVLink agent unit is not active (install/start the DM Link Connection Package first)"
      fi
    else
      die "MAVLink agent unit not found (install the DM Link Connection Package first)"
    fi
  else
    log "skip systemctl agent check (root=${ROOT:-/})"
  fi

  local id router server_name ca cert key
  {
    read -r id
    read -r router
    read -r server_name
    read -r ca
    read -r cert
    read -r key
  } < <(parse_agent_yaml)
  log "agent.yaml id=${id} router=${router} server_name=${server_name}"
  log "certs ca=${ca} cert=${cert} key=${key}"

  if [[ -z "${ROOT}" ]]; then
    local f
    for f in "${ca}" "${cert}" "${key}"; do
      if ! unit_identity_can_read "${f}"; then
        die "unit identity cannot read ${f}"
      fi
      log "readable by unit identity: ${f}"
    done
    if [[ -e "${CAMERA_DEV}" ]]; then
      if unit_identity_can_read "${CAMERA_DEV}"; then
        log "camera readable by unit identity: ${CAMERA_DEV}"
      else
        log "WARNING: unit identity cannot read ${CAMERA_DEV}"
      fi
    else
      log "WARNING: ${CAMERA_DEV} not present"
    fi
  fi

  if [[ -z "${ROOT}" ]]; then
    ensure_packages
  else
    log "skip apt (root=${ROOT:-/})"
  fi

  local tmp=""
  CHECK_TMP_DIR=""
  CHECK_TMP_CFG=""
  if [[ -z "${ROOT}" ]]; then
    make_unit_readable_temp_config
    tmp="${CHECK_TMP_CFG}"
    # shellcheck disable=SC2064
    trap "rm -rf '${CHECK_TMP_DIR}'" RETURN
  else
    tmp="$(mktemp "${TMPDIR:-/tmp}/video-check.XXXXXX.yaml")"
    # shellcheck disable=SC2064
    trap "rm -f '${tmp}'" RETURN
    generate_video_yaml_to "${tmp}"
  fi
  log "---- generated video.yaml ----"
  cat "${tmp}" >&2

  # Always the packaged video binary (the one install would copy), never
  # /usr/local/bin and never /usr/bin/mavlink-device-agent.
  local src bin
  src="$(find_source_binary)"
  bin="${src}"
  if [[ -z "${ROOT}" ]]; then
    if ! unit_identity_can_exec "${src}"; then
      [[ -n "${CHECK_TMP_DIR}" ]] || die "no temp dir for a unit-readable video binary copy"
      cp -a "${src}" "${CHECK_TMP_DIR}/mavlink-device-agent-video"
      chmod 0755 "${CHECK_TMP_DIR}/mavlink-device-agent-video"
      bin="${CHECK_TMP_DIR}/mavlink-device-agent-video"
      log "package directory not executable by unit identity; copied binary to ${bin}"
    fi
    run_video_check_as_user "${bin}" "${tmp}"
  else
    log "skip video --check (fake-root); packaged binary ${src}"
  fi
  log "CHECK OK"
}

do_install() {
  require_mavlink_agent
  resolve_unit_identity
  ensure_packages
  local src was_active=0
  src="$(find_source_binary)"
  if [[ -z "${ROOT}" ]] && unit_is_active; then
    was_active=1
    log "video unit currently active; will restart after files are in place"
  elif [[ -z "${ROOT}" ]]; then
    log "video unit not active; will enable --now after files are in place"
  fi
  # Files first (atomic). Do not stop the running unit before replace so an
  # abort midway leaves the previous process and prior on-disk binary usable.
  install_binary_atomic "${src}" "${BIN_DST}"
  write_video_yaml
  write_unit
  touch "${MARKER}"
  if [[ -n "${ROOT}" ]]; then
    log "skip systemctl (root=${ROOT:-/})"
    log "install complete (fake-root)"
    return 0
  fi
  systemctl daemon-reload
  # Post-install check runs exactly the path just installed. No other fallback.
  if [[ ! -x "${BIN_DST}" ]]; then
    die "installed video binary missing (expected ${BIN_DST})"
  fi
  run_video_check_as_user "${BIN_DST}" "${VIDEO_YAML}"
  if [[ "${was_active}" -eq 1 ]]; then
    log "restarting mavlink-device-agent-video (was already active)"
    systemctl restart mavlink-device-agent-video.service
  else
    log "enabling and starting mavlink-device-agent-video (fresh install)"
    systemctl enable --now mavlink-device-agent-video.service
  fi
  wait_active_and_status
  log "install complete"
}

case "${MODE}" in
  check) do_check ;;
  uninstall) do_uninstall ;;
  install) do_install ;;
  *) die "bad mode" ;;
esac
