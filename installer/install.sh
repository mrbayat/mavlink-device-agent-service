#!/usr/bin/env bash
# Install, check, or remove mavlink-device-agent and the optional camera service.
# Package dir: agent.yaml, ca.pem, client.pem, client.key, optional video.yaml,
# optional mavlink-device-agent-*.zip + checksum.sha256.
# Deb: the single .deb inside that zip, or the sibling of this installer
# (mavlink-device-agent_*_arm64.deb) after the software zip is extracted.
set -euo pipefail
shopt -u nullglob
shopt -u failglob

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="${SCRIPT_DIR}/$(basename -- "${BASH_SOURCE[0]}")"

PKG_NAME="mavlink-device-agent"
AGENT_SERVICE="mavlink-device-agent"
VIDEO_SERVICE="mavlink-device-agent-video"
AGENT_UNIT="${AGENT_SERVICE}.service"
VIDEO_UNIT="${VIDEO_SERVICE}.service"
AGENT_BIN="/usr/bin/mavlink-device-agent"
VIDEO_BIN="/usr/bin/mavlink-device-agent-video"
LEGACY_VIDEO_BIN="/usr/local/bin/mavlink-device-agent-video"
LEGACY_VIDEO_UNIT="/etc/systemd/system/mavlink-device-agent-video.service"
LEGACY_VIDEO_DROPIN="/etc/systemd/system/mavlink-device-agent-video.service.d"
INSTALL_ROOT="/etc/mavlink-device-agent"
CERTS_DIR="${INSTALL_ROOT}/certs"
CONFIG_PATH="${INSTALL_ROOT}/agent.yaml"
VIDEO_CONFIG_PATH="${INSTALL_ROOT}/video.yaml"
AGENT_USER="mavlink-agent"
AGENT_ZIP_GLOB="mavlink-device-agent-*.zip"
CHECKSUM_FILE="checksum.sha256"
AGENT_YAML="agent.yaml"
VIDEO_YAML="video.yaml"
CA_PEM="ca.pem"
CLIENT_PEM="client.pem"
CLIENT_KEY="client.key"
LOG_PREFIX="[mavlink-device-agent-install]"
SRT_PORT=8890
TOKEN_PORT=8443
BITRATE_BPS=1000000
GOP=20
LATENCY_MS=400
QUEUE_MS=500
VIDEO_CHECK_RUNTIME_DIR="mavlink-device-agent-video-check"

GST_PACKAGES=(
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

# EXIT traps must not depend on function-locals under set -u.
# Test-only hooks (never mentioned in user-facing errors):
#   MAVLINK_INSTALLER_SKIP_ARCH=1  — skip dpkg architecture check
#   MAVLINK_INSTALLER_SKIP_APT=1   — skip apt installs (host tools / GStreamer)
ACTION=""
ASSUME_YES=0
PACKAGE_DIR_ARG=""
PACKAGE_DIR=""
INSTALL_MODE=""
DEB_PATH=""
DEB_VERSION=""
INSTALL_TMPDIR=""
CHECK_TMP_DIR=""
REWRITE_TMP=""
VIDEO_CHECK_OUT=""
EXISTING_FOUND=0
EXISTING_ROWS=()
REMOVAL_DONE=0
VIDEO_CONFIG_SOURCE="absent"
VERIFY_RESULT="ok"
UNIT_USER=""
UNIT_GROUP=""
UNIT_SUPPLEMENTARY_GROUPS=""
AGENT_ID=""
AGENT_ROUTER=""
AGENT_SERVER_NAME=""
AGENT_CA_FILE=""
AGENT_CERT_FILE=""
AGENT_KEY_FILE=""
INSTALLED_ID=""
INSTALLED_VERSION=""

c_reset="" c_info="" c_ok="" c_warn="" c_err="" c_dbg=""
if [[ -t 2 ]]; then
  c_reset=$'\033[0m'
  c_info=$'\033[36m'
  c_ok=$'\033[32m'
  c_warn=$'\033[33m'
  c_err=$'\033[31m'
  c_dbg=$'\033[90m'
fi

on_exit() {
  if [[ -n "${REWRITE_TMP}" ]]; then
    rm -f -- "${REWRITE_TMP}" || true
  fi
  if [[ -n "${VIDEO_CHECK_OUT}" ]]; then
    rm -f -- "${VIDEO_CHECK_OUT}" || true
  fi
  if [[ -n "${INSTALL_TMPDIR}" && -d "${INSTALL_TMPDIR}" ]]; then
    case "${INSTALL_TMPDIR}" in
      */mavlink-device-agent-install.*) rm -rf -- "${INSTALL_TMPDIR}" || true ;;
    esac
  fi
  if [[ -n "${CHECK_TMP_DIR}" && -d "${CHECK_TMP_DIR}" ]]; then
    case "${CHECK_TMP_DIR}" in
      */video-check.*) rm -rf -- "${CHECK_TMP_DIR}" || true ;;
    esac
  fi
  INSTALL_TMPDIR=""
  CHECK_TMP_DIR=""
  REWRITE_TMP=""
  VIDEO_CHECK_OUT=""
}

log() {
  local level="$1"
  shift
  local color="${c_info}"
  case "${level}" in
    SUCCESS) color="${c_ok}" ;;
    WARNING) color="${c_warn}" ;;
    ERROR) color="${c_err}" ;;
    DEBUG) color="${c_dbg}" ;;
  esac
  printf '%s%s [%s]%s %s\n' "${color}" "${LOG_PREFIX}" "${level}" "${c_reset}" "$*" >&2
}

die() {
  log ERROR "$*"
  if [[ "${REMOVAL_DONE}" -eq 1 ]]; then
    cat >&2 <<EOF

================================================================================
NO WORKING INSTALLATION on this device.
Install was interrupted after the system was changed. Failed step:
  $*
Retry (after fixing the cause), from the package directory:
  sudo ${SCRIPT_PATH} --package-dir <DIR> --install ${INSTALL_MODE:-all} --yes
================================================================================
EOF
  elif [[ "${ACTION}" == "install" && "${EXISTING_FOUND}" -eq 1 ]]; then
    log WARNING "existing installation was left untouched"
  fi
  exit 1
}

usage() {
  cat <<EOF
Usage: sudo ${SCRIPT_PATH} [options]

  --install all|mavlink|camera   Install both, MAVLink only, or camera only
  --status                       Show package, unit, and legacy state
  --remove                       Stop, purge, and delete ${INSTALL_ROOT}
  --check                        Validate the package directory without changing the system
  --yes                          Confirm destructive actions (required when stdin is not a tty)
  --package-dir DIR              Directory with agent.yaml, PEMs, and optional zip
  -h, --help                     Show this help

With no action flags, a root menu is shown on a terminal.
Package dir defaults to the directory of ${AGENT_ZIP_GLOB} under the working
directory, ${SCRIPT_DIR}/.., or ${SCRIPT_DIR}/../.., otherwise the working directory.

Exit status: 0 ok (or install declined), 1 error, 2 video token check not verified.
EOF
}

set_action() {
  local next="$1"
  if [[ -n "${ACTION}" && "${ACTION}" != "${next}" ]]; then
    die "conflicting actions: ${ACTION} and ${next}"
  fi
  ACTION="${next}"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --install)
        [[ $# -ge 2 ]] || die "--install needs all|mavlink|camera"
        case "$2" in
          all|mavlink|camera) ;;
          *) die "--install must be all, mavlink, or camera" ;;
        esac
        set_action install
        INSTALL_MODE="$2"
        shift 2
        ;;
      --status)
        set_action status
        shift
        ;;
      --remove)
        set_action remove
        shift
        ;;
      --check)
        set_action check
        shift
        ;;
      --yes)
        ASSUME_YES=1
        shift
        ;;
      --package-dir)
        [[ $# -ge 2 ]] || die "--package-dir needs a directory"
        [[ -n "$2" ]] || die "--package-dir needs a directory"
        if [[ -n "${PACKAGE_DIR_ARG}" ]]; then
          die "--package-dir specified more than once"
        fi
        PACKAGE_DIR_ARG="$2"
        shift 2
        ;;
      -h|--help)
        set_action help
        shift
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done
}

confirm_destructive() {
  local prompt="$1"
  if [[ "${ASSUME_YES}" -eq 1 ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    die "non-interactive stdin; re-run with --yes to confirm this destructive action"
  fi
  local answer=""
  read -r -p "${prompt} " answer || true
  if [[ "${answer}" != "YES" ]]; then
    return 1
  fi
  return 0
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "root required; re-run with: sudo ${SCRIPT_PATH}"
  fi
}

require_arch() {
  if [[ "${MAVLINK_INSTALLER_SKIP_ARCH:-}" == "1" ]]; then
    log WARNING "architecture check skipped (test hook)"
    return 0
  fi
  local arch=""
  arch="$(dpkg --print-architecture 2>/dev/null || true)"
  if [[ "${arch}" != "arm64" ]]; then
    die "unsupported dpkg architecture '${arch:-unknown}' (need arm64)"
  fi
  log INFO "dpkg architecture ${arch}"
}

require_cmd() {
  local name="$1"
  if ! command -v "${name}" >/dev/null 2>&1; then
    die "required command not found: ${name}"
  fi
}

apt_install_packages() {
  local missing=("$@")
  if [[ ${#missing[@]} -eq 0 ]]; then
    return 0
  fi
  if [[ "${MAVLINK_INSTALLER_SKIP_APT:-}" == "1" ]]; then
    die "required packages missing (${missing[*]}) and apt skipped (test hook MAVLINK_INSTALLER_SKIP_APT=1)"
  fi
  require_cmd apt-get
  log INFO "installing with apt: ${missing[*]}"
  if ! apt-get update -qq; then
    die "apt-get update failed while installing: ${missing[*]}"
  fi
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -- "${missing[@]}"; then
    die "apt-get install failed: ${missing[*]}"
  fi
  log SUCCESS "installed with apt: ${missing[*]}"
}

ensure_host_tool_packages() {
  local missing=()
  if ! command -v unzip >/dev/null 2>&1; then
    missing+=("unzip")
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    missing+=("openssl")
  fi
  if ! python3 -c 'import yaml' >/dev/null 2>&1; then
    missing+=("python3-yaml")
  fi
  if [[ ${#missing[@]} -eq 0 ]]; then
    return 0
  fi
  apt_install_packages "${missing[@]}"
}

require_tools() {
  local cmd
  for cmd in sha256sum awk dpkg dpkg-deb systemctl python3 id getent; do
    require_cmd "${cmd}"
  done
  ensure_host_tool_packages
  require_cmd unzip
  require_cmd openssl
  if ! python3 -c 'import yaml' >/dev/null 2>&1; then
    die "python3 module 'yaml' not found after apt install"
  fi
}

require_priv_runner() {
  if ! command -v systemd-run >/dev/null 2>&1 && ! command -v setpriv >/dev/null 2>&1; then
    die "neither systemd-run nor setpriv available to run as unit identity"
  fi
}

mode_includes_mavlink() {
  [[ "${INSTALL_MODE}" == "all" || "${INSTALL_MODE}" == "mavlink" ]]
}

mode_includes_camera() {
  [[ "${INSTALL_MODE}" == "all" || "${INSTALL_MODE}" == "camera" ]]
}

trim_ws() {
  local var="$1"
  var="${var#"${var%%[![:space:]]*}"}"
  var="${var%"${var##*[![:space:]]}"}"
  printf '%s' "${var}"
}

resolve_package_dir() {
  if [[ -n "${PACKAGE_DIR_ARG}" ]]; then
    if [[ ! -d "${PACKAGE_DIR_ARG}" ]]; then
      die "package dir not found: ${PACKAGE_DIR_ARG}"
    fi
    PACKAGE_DIR="$(cd -- "${PACKAGE_DIR_ARG}" && pwd)" || die "cannot resolve package dir"
    log INFO "package dir: ${PACKAGE_DIR}"
    return 0
  fi

  local cwd parent grand
  cwd="$(pwd)"
  parent="$(cd -- "${SCRIPT_DIR}/.." && pwd)" || die "cannot resolve installer parent"
  grand="$(cd -- "${SCRIPT_DIR}/../.." && pwd)" || die "cannot resolve installer grandparent"

  local candidates=()
  candidates+=("${cwd}" "${parent}" "${grand}")
  local seen=" "
  local dir f
  local matches=()
  for dir in "${candidates[@]}"; do
    case "${seen}" in
      *" ${dir} "*) continue ;;
    esac
    seen+=" ${dir} "
    matches=()
    for f in "${dir}"/${AGENT_ZIP_GLOB}; do
      if [[ -f "${f}" ]]; then
        matches+=("${f}")
      fi
    done
    if [[ ${#matches[@]} -gt 1 ]]; then
      die "expected exactly one ${AGENT_ZIP_GLOB} in ${dir}; found ${#matches[@]}"
    fi
    if [[ ${#matches[@]} -eq 1 ]]; then
      PACKAGE_DIR="${dir}"
      log INFO "package dir: ${PACKAGE_DIR} (from $(basename -- "${matches[0]}"))"
      return 0
    fi
  done

  PACKAGE_DIR="${cwd}"
  log INFO "package dir: ${PACKAGE_DIR} (cwd; no ${AGENT_ZIP_GLOB} found)"
}

require_package_inputs() {
  local missing=()
  local name path
  for name in "${AGENT_YAML}" "${CA_PEM}" "${CLIENT_PEM}" "${CLIENT_KEY}"; do
    path="${PACKAGE_DIR}/${name}"
    if [[ ! -f "${path}" ]]; then
      missing+=("${name}")
    elif [[ ! -r "${path}" ]]; then
      missing+=("${name} (unreadable)")
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    die "missing required input file(s) in ${PACKAGE_DIR}: ${missing[*]}"
  fi
}

validate_zip() {
  local zip_path="$1"
  log INFO "validating zip archive: $(basename -- "${zip_path}")"
  if [[ ! -r "${zip_path}" ]]; then
    die "zip not readable: ${zip_path}"
  fi
  local out=""
  if ! out="$(unzip -t "${zip_path}" 2>&1)"; then
    printf '%s\n' "${out}" >&2
    die "zip integrity check failed (unzip -t): $(basename -- "${zip_path}")"
  fi
  log SUCCESS "zip integrity ok"
}

validate_checksum() {
  local zip_path="$1"
  local checksum_path="${PACKAGE_DIR}/${CHECKSUM_FILE}"
  if [[ ! -f "${checksum_path}" ]]; then
    die "missing ${CHECKSUM_FILE} for $(basename -- "${zip_path}")"
  fi
  log INFO "validating checksum against ${CHECKSUM_FILE}"
  local raw expected actual
  raw="$(awk 'NF { print $1; exit }' "${checksum_path}" | tr -d ' \t\r\n')"
  if [[ ! "${raw}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    die "${CHECKSUM_FILE}: expected 64 hex chars (SHA-256)"
  fi
  expected="$(printf '%s' "${raw}" | tr 'A-F' 'a-f')"
  actual="$(sha256sum "${zip_path}" | awk '{ print $1 }')"
  if [[ "${actual}" != "${expected}" ]]; then
    die "checksum mismatch: expected ${expected}, got ${actual}"
  fi
  log SUCCESS "checksum ok"
}

validate_agent_yaml() {
  local path="$1"
  local mode="$2"
  log INFO "validating $(basename -- "${path}") (${mode})"
  python3 - "${path}" "${mode}" <<'PY' || die "agent.yaml validation failed"
import sys
import yaml

path, mode = sys.argv[1], sys.argv[2]
if mode not in ("full", "identity", "auto"):
    print(f"internal: bad yaml mode {mode}", file=sys.stderr)
    sys.exit(1)

try:
    with open(path, "r", encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
except Exception as exc:
    print(f"agent.yaml: invalid syntax: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(doc, dict):
    print("agent.yaml: root must be a mapping", file=sys.stderr)
    sys.exit(1)

def require_str(key):
    val = doc.get(key)
    if not isinstance(val, str) or not val.strip():
        print(f"agent.yaml: {key}: required non-empty string", file=sys.stderr)
        sys.exit(1)
    return val.strip()

def split_host_port(field, value):
    if value.count(":") < 1:
        print(f"agent.yaml: {field}: must be host:port", file=sys.stderr)
        sys.exit(1)
    host, sep, port = value.rpartition(":")
    if not sep or not host or not port:
        print(f"agent.yaml: {field}: must be host:port", file=sys.stderr)
        sys.exit(1)
    return host, port

for key in ("router", "server_name", "ca_file", "cert_file", "key_file", "id"):
    require_str(key)

router_host, _ = split_host_port("router", doc["router"].strip())
if router_host.startswith("[") and not router_host.endswith("]"):
    print("agent.yaml: router: invalid host:port", file=sys.stderr)
    sys.exit(1)

run_full = mode == "full" or (mode == "auto" and "link" in doc)
if not run_full:
    sys.exit(0)

link = doc.get("link")
if not isinstance(link, dict):
    print("agent.yaml: link: required mapping", file=sys.stderr)
    sys.exit(1)

link_mode = link.get("mode")
if not isinstance(link_mode, str) or not link_mode.strip():
    print("agent.yaml: link.mode: required non-empty string", file=sys.stderr)
    sys.exit(1)
link_mode = link_mode.strip()

if link_mode == "serial":
    device = link.get("device")
    if not isinstance(device, str) or not device.strip():
        print("agent.yaml: link.device: required non-empty string for serial", file=sys.stderr)
        sys.exit(1)
    baud = link.get("baud")
    if not isinstance(baud, int) or isinstance(baud, bool) or baud <= 0:
        print("agent.yaml: link.baud: required integer > 0 for serial", file=sys.stderr)
        sys.exit(1)
elif link_mode == "udp":
    address = link.get("address")
    if not isinstance(address, str) or not address.strip():
        print("agent.yaml: link.address: required non-empty string for udp", file=sys.stderr)
        sys.exit(1)
    ahost, _ = split_host_port("link.address", address.strip())
    udp_mode = link.get("udp_mode")
    if udp_mode not in ("client", "server"):
        print("agent.yaml: link.udp_mode: must be 'client' or 'server'", file=sys.stderr)
        sys.exit(1)
    if udp_mode == "server":
        loopback = {"127.0.0.1", "localhost", "::1"}
        host_check = ahost[1:-1] if ahost.startswith("[") and ahost.endswith("]") else ahost
        if host_check not in loopback:
            print("agent.yaml: link.address: udp server requires loopback host", file=sys.stderr)
            sys.exit(1)
else:
    print(f"agent.yaml: link.mode: unsupported value {link_mode!r} (serial|udp)", file=sys.stderr)
    sys.exit(1)

if "identifier" in doc and doc["identifier"] is None:
    print("agent.yaml: identifier: must not be null when present", file=sys.stderr)
    sys.exit(1)
PY
  log SUCCESS "agent.yaml ok"
}

validate_video_yaml_syntax() {
  local path="$1"
  log INFO "validating $(basename -- "${path}")"
  python3 - "${path}" <<'PY' || die "video.yaml validation failed"
import sys
import yaml

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
except Exception as exc:
    print(f"video.yaml: invalid syntax: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc, dict):
    print("video.yaml: root must be a mapping", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc.get("video"), dict):
    print("video.yaml: video: required mapping", file=sys.stderr)
    sys.exit(1)
PY
  log SUCCESS "video.yaml syntax ok"
}

load_agent_identity() {
  local path="${PACKAGE_DIR}/${AGENT_YAML}"
  local out=""
  if ! out="$(python3 - "${path}" <<'PY'
import sys
import yaml

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
except Exception as exc:
    print(f"agent.yaml: invalid syntax: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc, dict):
    print("agent.yaml: root must be a mapping", file=sys.stderr)
    sys.exit(1)

def one(key):
    val = doc.get(key)
    if not isinstance(val, str) or not val.strip():
        print(f"agent.yaml: {key}: required non-empty string", file=sys.stderr)
        sys.exit(1)
    val = val.strip()
    if "\n" in val or "\r" in val:
        print(f"agent.yaml: {key}: must be a single line", file=sys.stderr)
        sys.exit(1)
    return val

for key in ("id", "router", "server_name", "ca_file", "cert_file", "key_file"):
    print(one(key))
PY
)"; then
    die "failed to read identity fields from agent.yaml"
  fi
  AGENT_ID=""
  AGENT_ROUTER=""
  AGENT_SERVER_NAME=""
  AGENT_CA_FILE=""
  AGENT_CERT_FILE=""
  AGENT_KEY_FILE=""
  {
    read -r AGENT_ID
    read -r AGENT_ROUTER
    read -r AGENT_SERVER_NAME
    read -r AGENT_CA_FILE
    read -r AGENT_CERT_FILE
    read -r AGENT_KEY_FILE
  } <<<"${out}"
  if [[ -z "${AGENT_ID}" || -z "${AGENT_ROUTER}" || -z "${AGENT_SERVER_NAME}" || -z "${AGENT_CA_FILE}" || -z "${AGENT_CERT_FILE}" || -z "${AGENT_KEY_FILE}" ]]; then
    die "agent.yaml identity fields are incomplete"
  fi
}

require_stream_safe_id() {
  python3 - "${AGENT_ID}" <<'PY' || die "agent.yaml id cannot be used as a video stream id"
import re
import sys
ident = sys.argv[1]
if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", ident):
    print(
        "agent.yaml id must match [A-Za-z0-9_-]{1,64} to derive streamid publish:dm/<id>/cam0",
        file=sys.stderr,
    )
    sys.exit(1)
PY
}

agent_yaml_link_mode() {
  local path="$1"
  python3 - "${path}" <<'PY' || die "failed to read link.mode from agent.yaml"
import sys
import yaml

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
except Exception as exc:
    print(f"agent.yaml: invalid syntax: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc, dict):
    print("agent.yaml: root must be a mapping", file=sys.stderr)
    sys.exit(1)
link = doc.get("link")
if not isinstance(link, dict):
    print("agent.yaml: link: required mapping", file=sys.stderr)
    sys.exit(1)
mode = link.get("mode")
if not isinstance(mode, str) or not mode.strip():
    print("agent.yaml: link.mode: required non-empty string", file=sys.stderr)
    sys.exit(1)
print(mode.strip())
PY
}

openssl_cert_dates_ok() {
  local path="$1"
  local label="$2"
  if ! openssl x509 -in "${path}" -noout >/dev/null 2>&1; then
    die "${label}: not a valid X.509 PEM certificate"
  fi
  local now end_epoch start_epoch
  now="$(date +%s)"
  if ! openssl x509 -in "${path}" -noout -checkend 0 >/dev/null 2>&1; then
    die "${label}: certificate is expired or not yet valid"
  fi
  start_epoch="$(openssl x509 -in "${path}" -noout -startdate 2>/dev/null | sed 's/^notBefore=//' | xargs -I{} date -d '{}' +%s 2>/dev/null || true)"
  if [[ -n "${start_epoch}" && "${now}" -lt "${start_epoch}" ]]; then
    die "${label}: certificate not yet valid (NotBefore in the future)"
  fi
  end_epoch="$(openssl x509 -in "${path}" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' | xargs -I{} date -d '{}' +%s 2>/dev/null || true)"
  if [[ -n "${end_epoch}" && "${now}" -gt "${end_epoch}" ]]; then
    die "${label}: certificate expired (NotAfter in the past)"
  fi
}

cert_common_name() {
  local path="$1"
  local subject
  subject="$(openssl x509 -in "${path}" -noout -subject -nameopt RFC2253 2>/dev/null || true)"
  python3 - "${subject}" <<'PY'
import sys
raw = sys.argv[1].strip()
lower = raw.lower()
if lower.startswith("subject="):
    raw = raw.split("=", 1)[1].strip()
parts = []
buf = []
esc = False
for ch in raw:
    if esc:
        buf.append(ch)
        esc = False
        continue
    if ch == "\\":
        esc = True
        continue
    if ch == ",":
        parts.append("".join(buf).strip())
        buf = []
        continue
    buf.append(ch)
if buf:
    parts.append("".join(buf).strip())
for part in parts:
    if part.startswith("CN="):
        print(part[3:].strip())
        raise SystemExit(0)
raise SystemExit(1)
PY
}

validate_certificates() {
  local ca client_pem client_key
  ca="${PACKAGE_DIR}/${CA_PEM}"
  client_pem="${PACKAGE_DIR}/${CLIENT_PEM}"
  client_key="${PACKAGE_DIR}/${CLIENT_KEY}"
  log INFO "validating certificates"
  openssl_cert_dates_ok "${ca}" "${CA_PEM}"
  openssl_cert_dates_ok "${client_pem}" "${CLIENT_PEM}"
  if [[ ! -s "${client_key}" ]]; then
    die "${CLIENT_KEY}: empty or missing"
  fi
  if ! openssl pkey -in "${client_key}" -noout >/dev/null 2>&1 \
    && ! openssl rsa -in "${client_key}" -check -noout >/dev/null 2>&1 \
    && ! openssl ec -in "${client_key}" -check -noout >/dev/null 2>&1; then
    die "${CLIENT_KEY}: not a valid PEM private key"
  fi
  local cert_pub key_pub
  cert_pub="$(openssl x509 -in "${client_pem}" -pubkey -noout 2>/dev/null || true)"
  key_pub="$(openssl pkey -in "${client_key}" -pubout 2>/dev/null || true)"
  if [[ -z "${cert_pub}" || -z "${key_pub}" ]]; then
    die "unable to extract public keys for ${CLIENT_PEM}/${CLIENT_KEY} match check"
  fi
  if [[ "${cert_pub}" != "${key_pub}" ]]; then
    die "${CLIENT_PEM} public key does not match ${CLIENT_KEY}"
  fi
  log SUCCESS "certificates ok"
}

validate_cn_matches_id() {
  local client_pem cn
  client_pem="${PACKAGE_DIR}/${CLIENT_PEM}"
  if ! cn="$(cert_common_name "${client_pem}")"; then
    die "unable to read CN from ${CLIENT_PEM}"
  fi
  if [[ -z "${cn}" ]]; then
    die "unable to read CN from ${CLIENT_PEM}"
  fi
  if [[ "${cn}" != "${AGENT_ID}" ]]; then
    die "client certificate CN (${cn}) does not match agent.yaml id (${AGENT_ID})"
  fi
  log SUCCESS "certificate CN matches id (${AGENT_ID})"
}

yaml_mode_for_action() {
  if [[ "${ACTION}" == "check" ]]; then
    printf '%s' "auto"
    return 0
  fi
  if [[ "${INSTALL_MODE}" == "camera" ]]; then
    printf '%s' "identity"
    return 0
  fi
  printf '%s' "full"
}

preflight_package() {
  require_arch
  require_tools
  if [[ "${ACTION}" != "check" ]]; then
    require_priv_runner
    if mode_includes_camera && [[ "${MAVLINK_INSTALLER_SKIP_APT:-}" != "1" ]]; then
      require_cmd apt-get
    fi
  fi
  resolve_package_dir
  require_package_inputs
  locate_deb
  local yaml_mode
  yaml_mode="$(yaml_mode_for_action)"
  validate_agent_yaml "${PACKAGE_DIR}/${AGENT_YAML}" "${yaml_mode}"
  load_agent_identity
  validate_certificates
  validate_cn_matches_id
  if [[ -f "${PACKAGE_DIR}/${VIDEO_YAML}" ]]; then
    if [[ "${ACTION}" == "check" ]] || mode_includes_camera; then
      validate_video_yaml_syntax "${PACKAGE_DIR}/${VIDEO_YAML}"
    fi
  fi
  if [[ "${ACTION}" != "check" ]] && mode_includes_camera && [[ ! -f "${PACKAGE_DIR}/${VIDEO_YAML}" ]]; then
    require_stream_safe_id
  fi
  if [[ "${ACTION}" != "check" ]] && mode_includes_mavlink; then
    local link_mode=""
    link_mode="$(agent_yaml_link_mode "${PACKAGE_DIR}/${AGENT_YAML}")"
    if [[ "${link_mode}" == "serial" ]]; then
      local detected=""
      detected="$(detect_serial_device)"
      log SUCCESS "serial device detected: ${detected}"
    else
      log INFO "link.mode=${link_mode}; skipping serial detect"
    fi
  fi
  log SUCCESS "preflight ok"
}

log_extracted_tree() {
  local dir="$1"
  local listing
  listing="$(find "${dir}" -mindepth 1 2>/dev/null | sed "s|^${dir}/||" | sort | head -n 50 || true)"
  if [[ -z "${listing}" ]]; then
    log WARNING "extract directory is empty: ${dir}"
    return 0
  fi
  log WARNING "extracted contents (first 50 paths):"
  local line
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    log WARNING "  ${line}"
  done <<<"${listing}"
}

find_deb_in_dir() {
  local dir="$1"
  local matches=()
  local f
  while IFS= read -r -d '' f; do
    case "${f}" in
      */__MACOSX/*|*/._*) continue ;;
    esac
    matches+=("${f}")
  done < <(find "${dir}" -type f -name '*.deb' -print0 2>/dev/null)
  if [[ ${#matches[@]} -eq 0 ]]; then
    log_extracted_tree "${dir}"
    return 1
  fi
  if [[ ${#matches[@]} -gt 1 ]]; then
    log ERROR "expected exactly one .deb inside agent zip; found ${#matches[@]}: ${matches[*]}"
    return 1
  fi
  printf '%s\n' "${matches[0]}"
}

assert_deb() {
  local deb="$1"
  if [[ ! -s "${deb}" ]]; then
    die "deb is empty: ${deb}"
  fi
  if ! dpkg-deb -I "${deb}" >/dev/null 2>&1; then
    die "not a valid deb: ${deb}"
  fi
  local pkg="" arch="" ver=""
  pkg="$(dpkg-deb -f "${deb}" Package 2>/dev/null || true)"
  arch="$(dpkg-deb -f "${deb}" Architecture 2>/dev/null || true)"
  ver="$(dpkg-deb -f "${deb}" Version 2>/dev/null || true)"
  if [[ "${pkg}" != "${PKG_NAME}" ]]; then
    die "deb package is '${pkg:-unknown}', expected ${PKG_NAME}"
  fi
  if [[ "${MAVLINK_INSTALLER_SKIP_ARCH:-}" != "1" && "${arch}" != "arm64" ]]; then
    die "deb architecture is '${arch:-unknown}', expected arm64"
  fi
  DEB_PATH="${deb}"
  DEB_VERSION="${ver:-unknown}"
  log INFO "deb ${pkg} ${ver:-unknown} arch ${arch:-unknown}: $(basename -- "${deb}")"
}

locate_deb() {
  if [[ -n "${DEB_PATH}" && -f "${DEB_PATH}" ]]; then
    return 0
  fi
  local matches=()
  local f zip_path
  for f in "${PACKAGE_DIR}"/${AGENT_ZIP_GLOB}; do
    if [[ -f "${f}" ]]; then
      matches+=("${f}")
    fi
  done
  if [[ ${#matches[@]} -gt 1 ]]; then
    die "expected exactly one ${AGENT_ZIP_GLOB} in ${PACKAGE_DIR}; found ${#matches[@]}"
  fi
  if [[ ${#matches[@]} -eq 1 ]]; then
    zip_path="${matches[0]}"
    validate_zip "${zip_path}"
    validate_checksum "${zip_path}"
    INSTALL_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/mavlink-device-agent-install.XXXXXX")"
    log INFO "extracting $(basename -- "${zip_path}") into ${INSTALL_TMPDIR}"
    if ! unzip -q "${zip_path}" -d "${INSTALL_TMPDIR}"; then
      die "failed to extract $(basename -- "${zip_path}")"
    fi
    local deb=""
    if ! deb="$(find_deb_in_dir "${INSTALL_TMPDIR}")"; then
      die "expected exactly one .deb inside $(basename -- "${zip_path}")"
    fi
    assert_deb "${deb}"
    return 0
  fi

  local parent sibling=()
  parent="$(cd -- "${SCRIPT_DIR}/.." && pwd)" || die "cannot resolve installer parent"
  for f in "${parent}"/mavlink-device-agent_*_arm64.deb; do
    if [[ ! -f "${f}" ]]; then
      continue
    fi
    case "${f}" in
      */._*) continue ;;
    esac
    sibling+=("${f}")
  done
  if [[ ${#sibling[@]} -gt 1 ]]; then
    die "expected exactly one sibling deb in ${parent}; found ${#sibling[@]}"
  fi
  if [[ ${#sibling[@]} -eq 1 ]]; then
    log INFO "using sibling deb ${sibling[0]}"
    assert_deb "${sibling[0]}"
    return 0
  fi
  die "no ${AGENT_ZIP_GLOB} in ${PACKAGE_DIR} and no mavlink-device-agent_*_arm64.deb in ${parent}"
}

list_serial_devices() {
  local f
  for f in /dev/ttyACM* /dev/ttyUSB*; do
    if [[ -e "${f}" ]]; then
      printf '%s\n' "${f}"
    fi
  done
}

list_serial_by_id() {
  local f
  for f in /dev/serial/by-id/*; do
    if [[ -e "${f}" ]]; then
      printf '%s\n' "${f}"
    fi
  done
}

usb_device_base() {
  local name="${1##*/}"
  printf '%s' "${name%-if[0-9][0-9]}"
}

# One USB device may expose several CDC interfaces (Pixhawk: -if00 MAVLink, -if02 console).
# Pick -if00. A by-id path survives ttyACM renumbering.
select_serial_by_id() {
  local links=("$@")
  local link base first_base=""
  local if_re='-if(0[1-9]|[1-9][0-9])$'
  for link in "${links[@]}"; do
    base="$(usb_device_base "${link}")"
    if [[ -z "${first_base}" ]]; then
      first_base="${base}"
    elif [[ "${base}" != "${first_base}" ]]; then
      die "multiple serial devices found: ${links[*]}; disconnect extras or leave exactly one, then retry"
    fi
  done
  if [[ ${#links[@]} -eq 1 ]]; then
    if [[ "${links[0]}" =~ ${if_re} ]]; then
      die "device ${first_base} exposes only ${links[0]}; its MAVLink interface -if00 is missing, reconnect the flight controller and retry"
    fi
    printf '%s' "${links[0]}"
    return 0
  fi
  for link in "${links[@]}"; do
    if [[ "${link}" == *-if00 ]]; then
      printf '%s' "${link}"
      return 0
    fi
  done
  die "device ${first_base} exposes ${#links[@]} serial interfaces without -if00: ${links[*]}; unplug the extra USB serial ports and retry"
}

detect_serial_device() {
  local links=()
  local devices=()
  local line
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    links+=("${line}")
  done < <(list_serial_by_id)
  if [[ ${#links[@]} -gt 0 ]]; then
    log DEBUG "serial by-id links: ${links[*]}"
    select_serial_by_id "${links[@]}"
    return 0
  fi
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    devices+=("${line}")
  done < <(list_serial_devices)
  if [[ ${#devices[@]} -eq 0 ]]; then
    die "no serial device found under /dev/serial/by-id, /dev/ttyACM* or /dev/ttyUSB*; connect the flight controller and retry"
  fi
  if [[ ${#devices[@]} -gt 1 ]]; then
    die "multiple serial devices found: ${devices[*]}; disconnect extras or leave exactly one, then retry"
  fi
  printf '%s' "${devices[0]}"
}

resolve_serial_and_rewrite_agent_yaml() {
  local yaml_path="$1"
  if [[ ! -f "${yaml_path}" ]]; then
    die "agent yaml not found: ${yaml_path}"
  fi
  local link_mode=""
  link_mode="$(agent_yaml_link_mode "${yaml_path}")"
  if [[ "${link_mode}" != "serial" ]]; then
    log INFO "link.mode=${link_mode}; leaving ${yaml_path} untouched (no serial rewrite)"
    return 0
  fi
  log INFO "resolving serial device from OS into ${yaml_path}"
  local detected=""
  detected="$(detect_serial_device)"

  local dir tmp baud=""
  dir="$(dirname -- "${yaml_path}")"
  tmp="$(mktemp "${dir}/.agent.yaml.XXXXXX")" || die "cannot stage rewrite of ${yaml_path}"
  REWRITE_TMP="${tmp}"
  if ! baud="$(python3 - "${yaml_path}" "${detected}" "${tmp}" <<'PY'
import sys
import yaml

path, device, dest = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(path, "r", encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
except Exception as exc:
    print(f"agent.yaml: invalid syntax: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc, dict):
    print("agent.yaml: root must be a mapping", file=sys.stderr)
    sys.exit(1)
link = doc.get("link")
if not isinstance(link, dict):
    print("agent.yaml: link: required mapping", file=sys.stderr)
    sys.exit(1)
if link.get("mode") != "serial":
    print("agent.yaml: link.mode: expected serial for rewrite", file=sys.stderr)
    sys.exit(1)
baud = link.get("baud")
if not isinstance(baud, int) or isinstance(baud, bool) or baud <= 0:
    print("agent.yaml: link.baud: required integer > 0 for serial", file=sys.stderr)
    sys.exit(1)
link["mode"] = "serial"
link["device"] = device
link["baud"] = baud
doc["link"] = link
try:
    with open(dest, "w", encoding="utf-8") as fh:
        yaml.safe_dump(doc, fh, default_flow_style=False, sort_keys=False, allow_unicode=True)
except Exception as exc:
    print(f"agent.yaml: failed to rewrite: {exc}", file=sys.stderr)
    sys.exit(1)
print(baud)
PY
)"; then
    rm -f -- "${tmp}"
    REWRITE_TMP=""
    die "failed to rewrite ${yaml_path} with detected serial device"
  fi

  validate_agent_yaml "${tmp}" "full"
  if [[ "${yaml_path}" == "${CONFIG_PATH}" ]]; then
    chown root:"${AGENT_USER}" "${tmp}" || die "failed to chown rewritten ${yaml_path}"
    chmod 0640 "${tmp}" || die "failed to chmod rewritten ${yaml_path}"
    mv -f -- "${tmp}" "${yaml_path}" || die "failed to install rewritten ${yaml_path}"
  else
    cat -- "${tmp}" > "${yaml_path}" || die "failed to write rewritten ${yaml_path}"
    rm -f -- "${tmp}"
  fi
  REWRITE_TMP=""
  log SUCCESS "serial configured device=${detected} baud=${baud} path=${yaml_path}"
}

add_row() {
  local name="$1"
  local state="$2"
  local hit="$3"
  EXISTING_ROWS+=("${name}|${state}")
  if [[ "${hit}" == "hit" ]]; then
    EXISTING_FOUND=1
  fi
}

describe_unit() {
  local unit="$1"
  if ! systemctl cat "${unit}" >/dev/null 2>&1; then
    printf '%s' "absent"
    return 1
  fi
  local active="" enabled=""
  active="$(systemctl is-active "${unit}" 2>/dev/null || true)"
  enabled="$(systemctl is-enabled "${unit}" 2>/dev/null || true)"
  printf '%s, %s' "${active:-unknown}" "${enabled:-unknown}"
  return 0
}

read_installed_id() {
  INSTALLED_ID="unknown"
  if [[ ! -f "${CONFIG_PATH}" ]]; then
    return 0
  fi
  local id=""
  if id="$(python3 - "${CONFIG_PATH}" <<'PY'
import sys
import yaml
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
except Exception:
    sys.exit(0)
if isinstance(doc, dict):
    val = doc.get("id")
    if isinstance(val, str) and val.strip():
        print(val.strip())
PY
)"; then
    if [[ -n "${id}" ]]; then
      INSTALLED_ID="${id}"
    fi
  fi
}

scan_existing() {
  EXISTING_FOUND=0
  EXISTING_ROWS=()
  INSTALLED_VERSION=""
  INSTALLED_ID="unknown"
  local ver="" state=""
  if ver="$(dpkg-query -W -f '${Version}' "${PKG_NAME}" 2>/dev/null)"; then
    INSTALLED_VERSION="${ver}"
    add_row "dpkg ${PKG_NAME}" "installed ${ver}" hit
  else
    add_row "dpkg ${PKG_NAME}" "absent" miss
  fi
  read_installed_id
  if state="$(describe_unit "${AGENT_UNIT}")"; then
    add_row "unit ${AGENT_UNIT}" "${state}" hit
  else
    add_row "unit ${AGENT_UNIT}" "absent" miss
  fi
  if state="$(describe_unit "${VIDEO_UNIT}")"; then
    add_row "unit ${VIDEO_UNIT}" "${state}" hit
  else
    add_row "unit ${VIDEO_UNIT}" "absent" miss
  fi
  if [[ -e "${LEGACY_VIDEO_BIN}" ]]; then
    add_row "legacy ${LEGACY_VIDEO_BIN}" "present" hit
  else
    add_row "legacy ${LEGACY_VIDEO_BIN}" "absent" miss
  fi
  if [[ -e "${LEGACY_VIDEO_UNIT}" ]]; then
    add_row "legacy ${LEGACY_VIDEO_UNIT}" "present" hit
  else
    add_row "legacy ${LEGACY_VIDEO_UNIT}" "absent" miss
  fi
  if [[ -d "${LEGACY_VIDEO_DROPIN}" ]]; then
    add_row "legacy ${LEGACY_VIDEO_DROPIN}" "present" hit
  else
    add_row "legacy ${LEGACY_VIDEO_DROPIN}" "absent" miss
  fi
  if [[ -e "${INSTALL_ROOT}" ]]; then
    add_row "${INSTALL_ROOT}" "present" hit
  else
    add_row "${INSTALL_ROOT}" "absent" miss
  fi
}

print_existing_table() {
  printf '\n%-62s %s\n' "COMPONENT" "STATE" >&2
  printf '%-62s %s\n' "installed id" "${INSTALLED_ID:-unknown}" >&2
  printf '%-62s %s\n' "installed version" "${INSTALLED_VERSION:-unknown}" >&2
  if [[ -n "${AGENT_ID}" ]]; then
    printf '%-62s %s\n' "package id" "${AGENT_ID}" >&2
  fi
  if [[ -n "${DEB_VERSION}" ]]; then
    printf '%-62s %s\n' "package version" "${DEB_VERSION}" >&2
  fi
  if [[ -n "${AGENT_ID}" && "${INSTALLED_ID}" != "unknown" && "${INSTALLED_ID}" != "${AGENT_ID}" ]]; then
    printf '%-62s %s\n' "id mismatch" "installed=${INSTALLED_ID} package=${AGENT_ID}" >&2
    log WARNING "replacing device id ${INSTALLED_ID} with package id ${AGENT_ID}"
  fi
  if [[ ${#EXISTING_ROWS[@]} -eq 0 ]]; then
    printf '\n' >&2
    return 0
  fi
  local row name state
  for row in "${EXISTING_ROWS[@]}"; do
    name="${row%%|*}"
    state="${row#*|}"
    printf '%-62s %s\n' "${name}" "${state}" >&2
  done
  printf '\n' >&2
}

stop_disable_units() {
  systemctl stop "${AGENT_UNIT}" >/dev/null 2>&1 || true
  systemctl stop "${VIDEO_UNIT}" >/dev/null 2>&1 || true
  systemctl disable "${AGENT_UNIT}" >/dev/null 2>&1 || true
  systemctl disable "${VIDEO_UNIT}" >/dev/null 2>&1 || true
}

remove_legacy_video() {
  if [[ "${LEGACY_VIDEO_DROPIN}" != "/etc/systemd/system/mavlink-device-agent-video.service.d" ]]; then
    die "refusing to remove unexpected drop-in path"
  fi
  if [[ -e "${LEGACY_VIDEO_BIN}" ]]; then
    rm -f -- "${LEGACY_VIDEO_BIN}"
    log INFO "removed ${LEGACY_VIDEO_BIN}"
  fi
  if [[ -e "${LEGACY_VIDEO_UNIT}" ]]; then
    rm -f -- "${LEGACY_VIDEO_UNIT}"
    log INFO "removed ${LEGACY_VIDEO_UNIT}"
  fi
  if [[ -d "${LEGACY_VIDEO_DROPIN}" ]]; then
    rm -rf -- "${LEGACY_VIDEO_DROPIN}"
    log INFO "removed ${LEGACY_VIDEO_DROPIN}"
  fi
  rm -f -- \
    "/etc/systemd/system/multi-user.target.wants/${AGENT_UNIT}" \
    "/etc/systemd/system/multi-user.target.wants/${VIDEO_UNIT}"
}

remove_install_root() {
  if [[ "${INSTALL_ROOT}" != "/etc/mavlink-device-agent" ]]; then
    die "refusing to remove unexpected path ${INSTALL_ROOT}"
  fi
  if [[ -e "${INSTALL_ROOT}" ]]; then
    rm -rf -- "${INSTALL_ROOT}"
    log INFO "removed ${INSTALL_ROOT}"
  else
    log INFO "${INSTALL_ROOT} already absent"
  fi
}

# Clear installer-managed files under the package-owned certs dir before dpkg
# purge so dpkg can remove the empty directory without "not empty so not removed".
clear_certs_dir_contents() {
  if [[ "${CERTS_DIR}" != "/etc/mavlink-device-agent/certs" ]]; then
    die "refusing to clear unexpected certs path ${CERTS_DIR}"
  fi
  if [[ ! -d "${CERTS_DIR}" ]]; then
    return 0
  fi
  rm -f -- \
    "${CERTS_DIR}/${CA_PEM}" \
    "${CERTS_DIR}/${CLIENT_PEM}" \
    "${CERTS_DIR}/${CLIENT_KEY}"
  # Any other installer leftovers under the constant certs path.
  find "${CERTS_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
}

perform_remove() {
  log INFO "removing previous installation"
  stop_disable_units
  remove_legacy_video
  clear_certs_dir_contents
  if [[ "${VIDEO_CONFIG_PATH}" == "/etc/mavlink-device-agent/video.yaml" ]]; then
    rm -f -- "${VIDEO_CONFIG_PATH}"
  fi
  if dpkg-query -W "${PKG_NAME}" >/dev/null 2>&1; then
    log INFO "purging package ${PKG_NAME}"
    if ! dpkg --purge "${PKG_NAME}"; then
      die "dpkg --purge ${PKG_NAME} failed"
    fi
  else
    log INFO "package ${PKG_NAME} is not installed"
  fi
  remove_install_root
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl reset-failed "${AGENT_UNIT}" >/dev/null 2>&1 || true
  systemctl reset-failed "${VIDEO_UNIT}" >/dev/null 2>&1 || true
  if id -u "${AGENT_USER}" >/dev/null 2>&1; then
    log INFO "keeping user ${AGENT_USER}"
  fi
  log SUCCESS "remove complete"
}

do_remove() {
  local mode="$1"
  if [[ "${mode}" == "prompt" ]]; then
    scan_existing
    if [[ "${EXISTING_FOUND}" -eq 0 ]]; then
      log INFO "nothing installed"
      return 0
    fi
    print_existing_table
    if ! confirm_destructive "Type YES to remove the installation:"; then
      return 1
    fi
  fi
  perform_remove
}

commit_staged_file() {
  local tmp="$1"
  local dest="$2"
  if ! chown root:"${AGENT_USER}" "${tmp}"; then
    rm -f -- "${tmp}"
    die "failed to chown ${dest}"
  fi
  if ! chmod 0640 "${tmp}"; then
    rm -f -- "${tmp}"
    die "failed to chmod ${dest}"
  fi
  if ! mv -f -- "${tmp}" "${dest}"; then
    rm -f -- "${tmp}"
    die "failed to install ${dest}"
  fi
}

atomic_install_file() {
  local src="$1"
  local dest="$2"
  local dir tmp
  if [[ ! -f "${src}" ]]; then
    die "missing source file: ${src}"
  fi
  dir="$(dirname -- "${dest}")"
  mkdir -p -- "${dir}"
  tmp="$(mktemp "${dir}/.install.XXXXXX")" || die "cannot stage ${dest}"
  if ! cp -f -- "${src}" "${tmp}"; then
    rm -f -- "${tmp}"
    die "failed to copy ${src}"
  fi
  commit_staged_file "${tmp}" "${dest}"
  log INFO "installed ${dest}"
}

write_derived_video_yaml() {
  local dest="$1"
  python3 - \
    "${dest}" \
    "${AGENT_ID}" \
    "${AGENT_ROUTER}" \
    "${AGENT_SERVER_NAME}" \
    "${AGENT_CA_FILE}" \
    "${AGENT_CERT_FILE}" \
    "${AGENT_KEY_FILE}" \
    "${BITRATE_BPS}" \
    "${GOP}" \
    "${LATENCY_MS}" \
    "${QUEUE_MS}" \
    "${SRT_PORT}" \
    "${TOKEN_PORT}" \
    <<'PY' || return 1
import re
import sys

if len(sys.argv) != 14:
    print("internal: video yaml args", file=sys.stderr)
    sys.exit(1)

dest = sys.argv[1]
ident = sys.argv[2]
router = sys.argv[3]
server_name = sys.argv[4]
ca = sys.argv[5]
cert = sys.argv[6]
key = sys.argv[7]
bitrate = sys.argv[8]
gop = sys.argv[9]
latency = sys.argv[10]
queue = sys.argv[11]
srt_port = sys.argv[12]
token_port = sys.argv[13]

def host_from_router(value):
    if value.count(":") < 1:
        print("router is not host:port", file=sys.stderr)
        sys.exit(1)
    host, sep, port = value.rpartition(":")
    if not host or not sep or not port:
        print("router is not host:port", file=sys.stderr)
        sys.exit(1)
    if host.startswith("[") and not host.endswith("]"):
        print("router: invalid host:port", file=sys.stderr)
        sys.exit(1)
    return host

def q(value, label):
    if not isinstance(value, str) or value.strip() == "" or value != value.strip():
        print(f"{label}: empty", file=sys.stderr)
        sys.exit(1)
    if any(ord(ch) < 32 for ch in value):
        print(f"{label}: contains control characters", file=sys.stderr)
        sys.exit(1)
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return '"' + escaped + '"'

if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", ident):
    print(
        "agent.yaml id must match [A-Za-z0-9_-]{1,64} to derive streamid publish:dm/<id>/cam0",
        file=sys.stderr,
    )
    sys.exit(1)

for label, raw in (
    ("bitrate", bitrate),
    ("gop", gop),
    ("latency", latency),
    ("queue", queue),
    ("srt_port", srt_port),
    ("token_port", token_port),
):
    if not raw.isdigit() or int(raw) <= 0:
        print(f"invalid numeric video setting {label}: {raw}", file=sys.stderr)
        sys.exit(1)

host = host_from_router(router.strip())
text = """# TRANSITIONAL: derived from agent.yaml until Management supplies video.yaml
video:
  enabled: true
  camera:
    device: auto
    width: 1280
    height: 720
    fps: 30
  encoder:
    bitrate_bps: {bitrate}
    gop: {gop}
  srt:
    address: {address}
    streamid: {streamid}
    latency_ms: {latency}
    peer_idle_timeout: 5s
    passphrase: ""
    queue_ms: {queue}
  auth:
    mode: token
    token_url: {token_url}
    server_name: {server_name}
    ca_file: {ca}
    cert_file: {cert}
    key_file: {key}
    timeout: 5s
  stall_timeout: 3s
  startup_timeout: 10s
  status_interval: 10s
""".format(
    bitrate=int(bitrate),
    gop=int(gop),
    latency=int(latency),
    queue=int(queue),
    address=q(host + ":" + srt_port, "srt address"),
    streamid=q("publish:dm/" + ident + "/cam0", "streamid"),
    token_url=q("https://" + host + ":" + token_port + "/v1/token", "token_url"),
    server_name=q(server_name.strip(), "server_name"),
    ca=q(ca.strip(), "ca_file"),
    cert=q(cert.strip(), "cert_file"),
    key=q(key.strip(), "key_file"),
)
with open(dest, "w", encoding="utf-8") as fh:
    fh.write(text)
PY
}

install_derived_video_yaml() {
  local dir tmp
  dir="$(dirname -- "${VIDEO_CONFIG_PATH}")"
  mkdir -p -- "${dir}"
  tmp="$(mktemp "${dir}/.video.yaml.XXXXXX")" || die "cannot stage video.yaml"
  if ! write_derived_video_yaml "${tmp}"; then
    rm -f -- "${tmp}"
    die "failed to derive video.yaml"
  fi
  commit_staged_file "${tmp}" "${VIDEO_CONFIG_PATH}"
  VIDEO_CONFIG_SOURCE="derived"
  log INFO "video.yaml was derived from agent.yaml"
}

install_configs() {
  if ! id -u "${AGENT_USER}" >/dev/null 2>&1; then
    die "user ${AGENT_USER} does not exist after package install"
  fi
  if ! getent group "${AGENT_USER}" >/dev/null 2>&1; then
    die "group ${AGENT_USER} does not exist after package install"
  fi
  mkdir -p -- "${CERTS_DIR}"
  chown root:"${AGENT_USER}" "${INSTALL_ROOT}" "${CERTS_DIR}"
  chmod 0750 "${INSTALL_ROOT}" "${CERTS_DIR}"
  atomic_install_file "${PACKAGE_DIR}/${CA_PEM}" "${CERTS_DIR}/${CA_PEM}"
  atomic_install_file "${PACKAGE_DIR}/${CLIENT_PEM}" "${CERTS_DIR}/${CLIENT_PEM}"
  atomic_install_file "${PACKAGE_DIR}/${CLIENT_KEY}" "${CERTS_DIR}/${CLIENT_KEY}"
  atomic_install_file "${PACKAGE_DIR}/${AGENT_YAML}" "${CONFIG_PATH}"
  if mode_includes_camera; then
    if [[ -f "${PACKAGE_DIR}/${VIDEO_YAML}" ]]; then
      atomic_install_file "${PACKAGE_DIR}/${VIDEO_YAML}" "${VIDEO_CONFIG_PATH}"
      VIDEO_CONFIG_SOURCE="supplied"
      log INFO "installed supplied video.yaml"
    else
      install_derived_video_yaml
    fi
  else
    VIDEO_CONFIG_SOURCE="absent"
  fi
  chown root:"${AGENT_USER}" "${INSTALL_ROOT}" "${CERTS_DIR}"
  chmod 0750 "${INSTALL_ROOT}" "${CERTS_DIR}"
  chmod 0640 \
    "${CONFIG_PATH}" \
    "${CERTS_DIR}/${CA_PEM}" \
    "${CERTS_DIR}/${CLIENT_PEM}" \
    "${CERTS_DIR}/${CLIENT_KEY}"
  chown root:"${AGENT_USER}" \
    "${CONFIG_PATH}" \
    "${CERTS_DIR}/${CA_PEM}" \
    "${CERTS_DIR}/${CLIENT_PEM}" \
    "${CERTS_DIR}/${CLIENT_KEY}"
  if [[ "${VIDEO_CONFIG_SOURCE}" != "absent" && -f "${VIDEO_CONFIG_PATH}" ]]; then
    chown root:"${AGENT_USER}" "${VIDEO_CONFIG_PATH}"
    chmod 0640 "${VIDEO_CONFIG_PATH}"
  fi
}

pkg_installed() {
  local name="$1"
  local status
  status="$(dpkg-query -W -f '${Status}' "${name}" 2>/dev/null || true)"
  [[ "${status}" == "install ok installed" ]]
}

ensure_gst_packages() {
  if [[ "${MAVLINK_INSTALLER_SKIP_APT:-}" == "1" ]]; then
    log WARNING "skipping apt camera packages (test hook)"
    return 0
  fi
  log INFO "checking apt packages: ${GST_PACKAGES[*]}"
  local missing=()
  local pkg
  for pkg in "${GST_PACKAGES[@]}"; do
    if ! pkg_installed "${pkg}"; then
      missing+=("${pkg}")
    fi
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    log INFO "apt packages already present"
    return 0
  fi
  apt_install_packages "${missing[@]}"
  log SUCCESS "gstreamer packages installed"
}

enable_start() {
  local svc="$1"
  log INFO "enabling and starting ${svc}"
  if ! systemctl enable --now "${svc}"; then
    systemctl --no-pager --full status "${svc}" || true
    die "systemctl enable --now ${svc} failed; see: journalctl -u ${svc} -xe"
  fi
  if ! systemctl is-active --quiet "${svc}"; then
    die "service ${svc} is not active after start; see: journalctl -u ${svc} -xe"
  fi
}

disable_stop() {
  local svc="$1"
  log INFO "disabling ${svc}"
  systemctl disable --now "${svc}" >/dev/null 2>&1 || true
  if systemctl is-active --quiet "${svc}"; then
    die "service ${svc} is still active after disable"
  fi
}

start_chosen() {
  systemctl daemon-reload >/dev/null 2>&1 || true
  if mode_includes_mavlink; then
    enable_start "${AGENT_SERVICE}"
  else
    disable_stop "${AGENT_SERVICE}"
  fi
  if mode_includes_camera; then
    enable_start "${VIDEO_SERVICE}"
  else
    disable_stop "${VIDEO_SERVICE}"
  fi
}

install_deb() {
  log INFO "installing package: $(basename -- "${DEB_PATH}")"
  if ! dpkg -i "${DEB_PATH}"; then
    die "dpkg -i failed for $(basename -- "${DEB_PATH}")"
  fi
  log SUCCESS "dpkg install ok"
}

read_unit_file_key() {
  local unit="$1"
  local key="$2"
  local f val
  for f in \
    "/etc/systemd/system/${unit}" \
    "/lib/systemd/system/${unit}" \
    "/usr/lib/systemd/system/${unit}"
  do
    if [[ -f "${f}" ]]; then
      val="$(awk -F= -v k="${key}" '$1 == k { print $2; exit }' "${f}")"
      val="$(trim_ws "${val}")"
      if [[ -n "${val}" ]]; then
        printf '%s' "${val}"
        return 0
      fi
    fi
  done
  return 1
}

read_unit_key() {
  local unit="$1"
  local key="$2"
  local val=""
  if command -v systemctl >/dev/null 2>&1; then
    val="$(systemctl show -p "${key}" --value "${unit}" 2>/dev/null || true)"
    val="$(trim_ws "${val}")"
    if [[ -n "${val}" && "${val}" != "[not set]" ]]; then
      printf '%s' "${val}"
      return 0
    fi
  fi
  read_unit_file_key "${unit}" "${key}"
}

resolve_unit_identity() {
  local unit="${VIDEO_UNIT}"
  if ! systemctl cat "${unit}" >/dev/null 2>&1; then
    unit="${AGENT_UNIT}"
  fi
  local user="" group="" supp=""
  if ! user="$(read_unit_key "${unit}" User)"; then
    user="${AGENT_USER}"
    log WARNING "could not read User= ; using ${user}"
  fi
  if ! group="$(read_unit_key "${unit}" Group)"; then
    group="${user}"
  fi
  if ! supp="$(read_unit_key "${VIDEO_UNIT}" SupplementaryGroups)"; then
    if ! supp="$(read_unit_key "${AGENT_UNIT}" SupplementaryGroups)"; then
      supp="dialout video"
    fi
  fi
  if ! id "${user}" >/dev/null 2>&1; then
    die "unit user ${user} does not exist"
  fi
  UNIT_USER="${user}"
  UNIT_GROUP="${group}"
  UNIT_SUPPLEMENTARY_GROUPS="${supp}"
  log INFO "unit identity user=${UNIT_USER} group=${UNIT_GROUP} supplementary_groups=${UNIT_SUPPLEMENTARY_GROUPS}"
}

run_as_unit_identity() {
  local runtime_name="$1"
  shift
  if [[ $# -eq 0 ]]; then
    die "internal: missing command for unit identity"
  fi
  if [[ -z "${UNIT_USER}" || -z "${UNIT_GROUP}" ]]; then
    die "unit identity is not resolved"
  fi
  if command -v systemd-run >/dev/null 2>&1; then
    log DEBUG "systemd-run User=${UNIT_USER} Group=${UNIT_GROUP} SupplementaryGroups=${UNIT_SUPPLEMENTARY_GROUPS} RuntimeDirectory=${runtime_name}: $*"
    systemd-run --quiet --wait --pipe --collect \
      -p "User=${UNIT_USER}" \
      -p "Group=${UNIT_GROUP}" \
      -p "SupplementaryGroups=${UNIT_SUPPLEMENTARY_GROUPS}" \
      -p "RuntimeDirectory=${runtime_name}" \
      -p "RuntimeDirectoryMode=0700" \
      -- "$@" || return $?
    return 0
  fi
  if command -v setpriv >/dev/null 2>&1; then
    local runtime_path="/run/${runtime_name}"
    mkdir -p -- "${runtime_path}"
    chown "${UNIT_USER}:${UNIT_GROUP}" "${runtime_path}"
    chmod 0700 "${runtime_path}"
    local groups_csv
    groups_csv="$(printf '%s' "${UNIT_SUPPLEMENTARY_GROUPS}" | tr -s '[:space:]' ',')"
    groups_csv="${groups_csv#,}"
    groups_csv="${groups_csv%,}"
    if [[ -z "${groups_csv}" ]]; then
      die "unit supplementary groups are empty"
    fi
    log DEBUG "setpriv uid=${UNIT_USER} gid=${UNIT_GROUP} groups=${groups_csv}: $*"
    setpriv --reuid="${UNIT_USER}" --regid="${UNIT_GROUP}" \
      --groups="${groups_csv}" \
      -- env "RUNTIME_DIRECTORY=${runtime_path}" "$@" || return $?
    return 0
  fi
  die "neither systemd-run nor setpriv available to run as unit identity"
}

verify_readable() {
  local path="$1"
  if run_as_unit_identity "${VIDEO_CHECK_RUNTIME_DIR}" test -r "${path}"; then
    log SUCCESS "readable by ${UNIT_USER}: ${path}"
    return 0
  fi
  die "unit identity cannot read ${path}"
}

classify_video_check() {
  local rc="$1"
  local output="$2"
  if [[ -n "${output}" ]]; then
    printf '%s\n' "${output}" >&2
  fi
  local has_fatal=0 has_token=0 has_camera=0
  local line
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    case "${line}" in
      "FAIL camera"*) has_camera=1 ;;
      "FAIL token"*) has_token=1 ;;
      FAIL\ *) has_fatal=1 ;;
    esac
  done < <(grep -E '^FAIL ' <<<"${output}" || true)
  if [[ "${has_fatal}" -eq 1 ]]; then
    die "video --check failed (rc=${rc})"
  fi
  if [[ "${has_token}" -eq 1 ]]; then
    VERIFY_RESULT="token"
    log ERROR "NOT VERIFIED"
    return 0
  fi
  if [[ "${has_camera}" -eq 1 ]]; then
    VERIFY_RESULT="camera"
    log WARNING "video --check reported FAIL camera; continuing"
    return 0
  fi
  if [[ "${rc}" -ne 0 ]]; then
    die "video --check failed (rc=${rc})"
  fi
  VERIFY_RESULT="ok"
  log SUCCESS "video --check passed"
}

run_video_check() {
  local bin="$1"
  local cfg="$2"
  if [[ ! -x "${bin}" ]]; then
    die "video binary is not executable: ${bin}"
  fi
  if [[ ! -f "${cfg}" ]]; then
    die "video config missing: ${cfg}"
  fi
  require_priv_runner
  VIDEO_CHECK_OUT="$(mktemp "${TMPDIR:-/tmp}/mavlink-video-check-out.XXXXXX")" || die "cannot capture video --check"
  local rc=0
  log INFO "running video --check --config ${cfg}"
  set +e
  run_as_unit_identity "${VIDEO_CHECK_RUNTIME_DIR}" "${bin}" video --check --config "${cfg}" >"${VIDEO_CHECK_OUT}" 2>&1
  rc=$?
  set -e
  local output=""
  output="$(cat -- "${VIDEO_CHECK_OUT}" || true)"
  rm -f -- "${VIDEO_CHECK_OUT}"
  VIDEO_CHECK_OUT=""
  classify_video_check "${rc}" "${output}"
}

verify_installation() {
  resolve_unit_identity
  verify_readable "${CONFIG_PATH}"
  verify_readable "${CERTS_DIR}/${CA_PEM}"
  verify_readable "${CERTS_DIR}/${CLIENT_PEM}"
  verify_readable "${CERTS_DIR}/${CLIENT_KEY}"
  if mode_includes_camera; then
    verify_readable "${VIDEO_CONFIG_PATH}"
    if [[ ! -x "${VIDEO_BIN}" ]]; then
      die "video binary missing: ${VIDEO_BIN}"
    fi
    run_video_check "${VIDEO_BIN}" "${VIDEO_CONFIG_PATH}"
  fi
}

unit_last_journal_line() {
  local unit="$1"
  local line=""
  if ! command -v journalctl >/dev/null 2>&1; then
    printf '%s' ""
    return 0
  fi
  line="$(journalctl -u "${unit}" -n 80 --no-pager 2>/dev/null | grep 'event=status' | tail -n 1 || true)"
  if [[ -z "${line}" ]]; then
    line="$(journalctl -u "${unit}" -n 1 --no-pager -o cat 2>/dev/null || true)"
  fi
  printf '%s' "${line}"
}

print_unit_status_lines() {
  local unit="$1"
  local active="" enabled="" last=""
  if ! systemctl cat "${unit}" >/dev/null 2>&1; then
    log INFO "unit ${unit}: absent"
    return 0
  fi
  active="$(systemctl is-active "${unit}" 2>/dev/null || true)"
  enabled="$(systemctl is-enabled "${unit}" 2>/dev/null || true)"
  log INFO "unit ${unit}: enabled=${enabled:-unknown} active=${active:-unknown}"
  if [[ "${active}" == "active" ]]; then
    last="$(unit_last_journal_line "${unit}")"
    if [[ -n "${last}" ]]; then
      log INFO "unit ${unit} last: ${last}"
    fi
  fi
}

print_summary() {
  local ver=""
  ver="$(dpkg-query -W -f '${Version}' "${PKG_NAME}" 2>/dev/null || true)"
  log INFO "install summary"
  log INFO "mode: ${INSTALL_MODE}"
  log INFO "package: ${PKG_NAME} ${ver:-unknown}"
  log INFO "id: ${AGENT_ID:-unknown}"
  print_unit_status_lines "${AGENT_UNIT}"
  print_unit_status_lines "${VIDEO_UNIT}"
  log INFO "agent.yaml: ${CONFIG_PATH}"
  if [[ "${VIDEO_CONFIG_SOURCE}" == "absent" ]]; then
    log INFO "video.yaml: not installed"
  else
    log INFO "video.yaml: ${VIDEO_CONFIG_PATH} (${VIDEO_CONFIG_SOURCE})"
  fi
  log INFO "certs: ${CERTS_DIR} (root:${AGENT_USER} 0640, directory 0750)"
  case "${VERIFY_RESULT}" in
    token) log ERROR "verification: NOT VERIFIED" ;;
    camera) log WARNING "verification: FAIL camera (install kept)" ;;
    *) log SUCCESS "verification: ok" ;;
  esac
}

do_install() {
  require_root
  if [[ -z "${INSTALL_MODE}" ]]; then
    die "install mode not set"
  fi
  VERIFY_RESULT="ok"
  VIDEO_CONFIG_SOURCE="absent"
  REMOVAL_DONE=0
  log INFO "starting install (${INSTALL_MODE})"
  preflight_package
  scan_existing
  if [[ "${EXISTING_FOUND}" -eq 1 ]]; then
    print_existing_table
    if ! confirm_destructive "Type YES to remove the existing installation and continue:"; then
      log WARNING "install cancelled; system left untouched"
      exit 0
    fi
  else
    log INFO "no existing installation"
  fi
  if mode_includes_camera; then
    ensure_gst_packages
  fi
  if mode_includes_mavlink; then
    resolve_serial_and_rewrite_agent_yaml "${PACKAGE_DIR}/${AGENT_YAML}"
  else
    log INFO "camera-only install; skipping serial detect"
  fi
  if [[ "${EXISTING_FOUND}" -eq 1 ]]; then
    perform_remove
    REMOVAL_DONE=1
  fi
  install_deb
  # Package is on disk; later failures must show the no-working retry block.
  REMOVAL_DONE=1
  install_configs
  start_chosen
  verify_installation
  print_summary
  if [[ "${VERIFY_RESULT}" == "token" ]]; then
    exit 2
  fi
  log SUCCESS "install complete"
}

do_status() {
  require_root
  require_tools
  scan_existing
  print_existing_table
  if [[ "${EXISTING_FOUND}" -eq 0 ]]; then
    log INFO "not installed"
    return 0
  fi
  local ver="" id=""
  ver="$(dpkg-query -W -f '${Version}' "${PKG_NAME}" 2>/dev/null || true)"
  id="${INSTALLED_ID}"
  log INFO "package: ${PKG_NAME} ${ver:-unknown}"
  log INFO "id: ${id:-unknown}"
  print_unit_status_lines "${AGENT_UNIT}"
  print_unit_status_lines "${VIDEO_UNIT}"
}

do_logs() {
  require_root
  require_cmd journalctl
  local args=()
  if systemctl cat "${AGENT_UNIT}" >/dev/null 2>&1; then
    args+=("-u" "${AGENT_SERVICE}")
  fi
  if systemctl cat "${VIDEO_UNIT}" >/dev/null 2>&1; then
    args+=("-u" "${VIDEO_SERVICE}")
  fi
  if [[ ${#args[@]} -eq 0 ]]; then
    die "no installed unit to follow"
  fi
  log INFO "following journal (Ctrl+C to return)"
  journalctl "${args[@]}" -f || true
}

unit_is_selected() {
  local unit="$1"
  if ! systemctl cat "${unit}" >/dev/null 2>&1; then
    return 1
  fi
  if systemctl is-enabled --quiet "${unit}" 2>/dev/null; then
    return 0
  fi
  if systemctl is-active --quiet "${unit}" 2>/dev/null; then
    return 0
  fi
  return 1
}

restart_one_unit() {
  local unit="$1"
  log INFO "restarting ${unit}"
  if ! systemctl restart "${unit}"; then
    log ERROR "systemctl restart ${unit} failed; see: journalctl -u ${unit} -xe"
    return 1
  fi
  systemctl --no-pager --full status "${unit}" | head -n 20 || true
  return 0
}

do_restart() {
  require_root
  local did=0 failed=0
  if unit_is_selected "${AGENT_UNIT}"; then
    did=1
    # Subshell so a serial detect die() cannot skip the video restart below.
    if ! (
      if [[ ! -f "${CONFIG_PATH}" ]]; then
        log ERROR "installed config missing: ${CONFIG_PATH}"
        exit 1
      fi
      require_tools
      local link_mode=""
      link_mode="$(agent_yaml_link_mode "${CONFIG_PATH}")"
      if [[ "${link_mode}" == "serial" ]]; then
        resolve_serial_and_rewrite_agent_yaml "${CONFIG_PATH}"
      else
        log INFO "link.mode=${link_mode}; skipping serial re-detect for restart"
      fi
      restart_one_unit "${AGENT_SERVICE}"
    ); then
      log ERROR "agent restart failed"
      failed=1
    fi
  fi
  if unit_is_selected "${VIDEO_UNIT}"; then
    did=1
    if ! restart_one_unit "${VIDEO_SERVICE}"; then
      failed=1
    fi
  fi
  if [[ "${did}" -eq 0 ]]; then
    die "no enabled unit to restart"
  fi
  if [[ "${failed}" -eq 1 ]]; then
    die "one or more unit restarts failed"
  fi
  log SUCCESS "restart complete"
}

do_stop() {
  require_root
  local did=0
  if systemctl cat "${AGENT_UNIT}" >/dev/null 2>&1; then
    log INFO "stopping ${AGENT_SERVICE}"
    if ! systemctl stop "${AGENT_SERVICE}"; then
      die "systemctl stop ${AGENT_SERVICE} failed"
    fi
    did=1
  fi
  if systemctl cat "${VIDEO_UNIT}" >/dev/null 2>&1; then
    log INFO "stopping ${VIDEO_SERVICE}"
    if ! systemctl stop "${VIDEO_SERVICE}"; then
      die "systemctl stop ${VIDEO_SERVICE} failed"
    fi
    did=1
  fi
  if [[ "${did}" -eq 0 ]]; then
    die "no installed unit to stop"
  fi
  log SUCCESS "stop complete"
}

ensure_check_tmp() {
  if [[ -n "${CHECK_TMP_DIR}" && -d "${CHECK_TMP_DIR}" ]]; then
    return 0
  fi
  CHECK_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/video-check.XXXXXX")"
  chmod 0755 "${CHECK_TMP_DIR}"
}

stage_unit_readable_file() {
  local src="$1"
  ensure_check_tmp
  local dest
  dest="${CHECK_TMP_DIR}/$(basename -- "${src}")"
  cp -f -- "${src}" "${dest}"
  chown "root:${UNIT_GROUP}" "${dest}"
  chmod 0640 "${dest}"
  printf '%s' "${dest}"
}

maybe_runtime_check() {
  if [[ ! -e "${AGENT_BIN}" && ! -e "${VIDEO_BIN}" ]]; then
    log INFO "packaged binaries not installed; skipped readability and video --check"
    return 0
  fi
  require_priv_runner
  resolve_unit_identity
  local path
  for path in \
    "${CONFIG_PATH}" \
    "${VIDEO_CONFIG_PATH}" \
    "${CERTS_DIR}/${CA_PEM}" \
    "${CERTS_DIR}/${CLIENT_PEM}" \
    "${CERTS_DIR}/${CLIENT_KEY}"
  do
    if [[ -f "${path}" ]]; then
      verify_readable "${path}"
    fi
  done
  if [[ ! -e "${VIDEO_BIN}" ]]; then
    log INFO "video binary not installed; skipped video --check"
    return 0
  fi
  if [[ ! -x "${VIDEO_BIN}" ]]; then
    die "video binary is not executable: ${VIDEO_BIN}"
  fi
  local cfg=""
  if [[ -f "${VIDEO_CONFIG_PATH}" ]]; then
    cfg="${VIDEO_CONFIG_PATH}"
  elif [[ -f "${PACKAGE_DIR}/${VIDEO_YAML}" ]]; then
    ensure_check_tmp
    cfg="$(stage_unit_readable_file "${PACKAGE_DIR}/${VIDEO_YAML}")"
  elif [[ -f "${AGENT_CA_FILE}" && -f "${AGENT_CERT_FILE}" && -f "${AGENT_KEY_FILE}" ]]; then
    ensure_check_tmp
    cfg="${CHECK_TMP_DIR}/video.yaml"
    if ! write_derived_video_yaml "${cfg}"; then
      die "failed to derive video.yaml for check"
    fi
    chown "root:${UNIT_GROUP}" "${cfg}"
    chmod 0640 "${cfg}"
    log INFO "video.yaml was derived from agent.yaml"
  else
    log WARNING "video binary present but no readable video config and certs; skipped video --check"
    return 0
  fi
  run_video_check "${VIDEO_BIN}" "${cfg}"
}

do_check() {
  require_root
  VERIFY_RESULT="ok"
  VIDEO_CONFIG_SOURCE="absent"
  log INFO "check mode (no changes)"
  preflight_package
  maybe_runtime_check
  if [[ "${VERIFY_RESULT}" == "token" ]]; then
    exit 2
  fi
  if [[ "${VERIFY_RESULT}" == "camera" ]]; then
    log WARNING "check finished with camera warning"
    return 0
  fi
  log SUCCESS "check ok"
}

print_menu() {
  cat <<EOF >&2

mavlink-device-agent installer
  1) Install both (MAVLink and camera)
  2) Install MAVLink only
  3) Install camera only
  4) Status
  5) Logs
  6) Restart
  7) Stop
  8) Remove
  9) Exit
EOF
}

menu_loop() {
  while true; do
    print_menu
    local choice=""
    read -r -p "Select [1-9]: " choice || true
    case "${choice}" in
      1)
        ACTION="install"
        INSTALL_MODE="all"
        do_install
        ;;
      2)
        ACTION="install"
        INSTALL_MODE="mavlink"
        do_install
        ;;
      3)
        ACTION="install"
        INSTALL_MODE="camera"
        do_install
        ;;
      4) do_status ;;
      5) do_logs ;;
      6) do_restart ;;
      7) do_stop ;;
      8)
        if ! do_remove prompt; then
          log WARNING "remove cancelled"
        fi
        ;;
      9)
        log INFO "exit"
        exit 0
        ;;
      *)
        log WARNING "invalid choice: ${choice:-}"
        ;;
    esac
  done
}

main() {
  parse_args "$@"
  if [[ "${ACTION}" == "help" ]]; then
    usage
    exit 0
  fi
  trap on_exit EXIT
  export DEBIAN_FRONTEND=noninteractive
  require_root
  case "${ACTION}" in
    install) do_install ;;
    status) do_status ;;
    remove)
      if ! do_remove prompt; then
        exit 0
      fi
      ;;
    check) do_check ;;
    "")
      if [[ ! -t 0 ]]; then
        die "no terminal on stdin; pass --install, --status, --remove, or --check (use --yes for destructive actions)"
      fi
      menu_loop
      ;;
    *)
      die "unknown action: ${ACTION}"
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
