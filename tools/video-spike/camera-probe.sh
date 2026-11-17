#!/usr/bin/env bash
# Phase 0 D2 — discover USB camera + Pi platform capabilities.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_ROOT="${OUT_ROOT:-${SCRIPT_DIR}/out}"
CHECK_ONLY=0

usage() {
  cat <<'EOF'
Usage: camera-probe.sh [--check] [--out DIR]

  --check   Report missing apt packages / tools; exit 1 if any are missing.
  --out DIR Output root (default: ./out next to this script).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --out) OUT_ROOT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

REQUIRED_PKGS=(
  v4l-utils
  gstreamer1.0-tools
  gstreamer1.0-plugins-base
  gstreamer1.0-plugins-good
  gstreamer1.0-plugins-bad
  gstreamer1.0-libav
  python3-gi
  gir1.2-gstreamer-1.0
  gir1.2-gst-plugins-base-1.0
)
REQUIRED_CMDS=(v4l2-ctl gst-inspect-1.0 gst-launch-1.0 python3)

echo "==> camera-probe: checking prerequisites"
MISSING=()
for cmd in "${REQUIRED_CMDS[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
if ! command -v vcgencmd >/dev/null 2>&1; then
  echo "note: vcgencmd not found (optional on non-Pi; expected on Raspberry Pi OS)"
fi

if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "missing commands: ${MISSING[*]}"
  echo "suggested apt packages: ${REQUIRED_PKGS[*]}"
  [[ "$CHECK_ONLY" -eq 1 ]] && exit 1
  echo "continuing; some sections will be incomplete" >&2
elif [[ "$CHECK_ONLY" -eq 1 ]]; then
  echo "all required commands present"
  echo "suggested apt packages (for install if needed): ${REQUIRED_PKGS[*]}"
  exit 0
fi

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT_ROOT}/camera-probe-${TS}"
mkdir -p "$OUT"
echo "==> writing results to ${OUT}"

{
  echo "timestamp_utc=${TS}"
  echo "hostname=$(hostname 2>/dev/null || true)"
  echo "uname=$(uname -a 2>/dev/null || true)"
  if [[ -r /etc/os-release ]]; then
    echo "----- /etc/os-release -----"
    cat /etc/os-release
  fi
  if [[ -r /proc/device-tree/model ]]; then
    echo "----- model -----"
    tr -d '\0' </proc/device-tree/model; echo
  fi
  if command -v vcgencmd >/dev/null 2>&1; then
    echo "throttled=$(vcgencmd get_throttled 2>/dev/null || true)"
    echo "temp=$(vcgencmd measure_temp 2>/dev/null || true)"
  fi
  echo "----- memory -----"
  free -h 2>/dev/null || true
  echo "----- cpu -----"
  nproc 2>/dev/null || true
  lscpu 2>/dev/null || true
} >"${OUT}/platform.txt"

if command -v v4l2-ctl >/dev/null 2>&1; then
  v4l2-ctl --list-devices >"${OUT}/list-devices.txt" 2>&1 || true
  mkdir -p "${OUT}/devices"
  shopt -s nullglob
  for node in /dev/video*; do
    base="$(basename "$node")"
    echo "==> probing ${node}"
    {
      echo "===== ${node} --all ====="
      v4l2-ctl -d "$node" --all 2>&1 || true
      echo "===== ${node} --list-formats-ext ====="
      v4l2-ctl -d "$node" --list-formats-ext 2>&1 || true
      echo "===== ${node} --list-ctrls-menus ====="
      v4l2-ctl -d "$node" --list-ctrls-menus 2>&1 || true
    } >"${OUT}/devices/${base}.txt"
  done
  shopt -u nullglob
else
  echo "v4l2-ctl missing" >"${OUT}/list-devices.txt"
fi

GST_ELEMS=(v4l2src v4l2h264enc v4l2jpegdec jpegdec v4l2convert h264parse mpegtsmux fdsink fpsdisplaysink fakesink)
{
  echo "gst-inspect presence:"
  for el in "${GST_ELEMS[@]}"; do
    if command -v gst-inspect-1.0 >/dev/null 2>&1 && gst-inspect-1.0 "$el" >/dev/null 2>&1; then
      echo "PRESENT  ${el}"
    else
      echo "MISSING  ${el}"
    fi
  done
} >"${OUT}/gstreamer-elements.txt"

# Summary: USB via uvcvideo, formats only from camera nodes, H.264 video encode node.
python3 - "$OUT" <<'PY'
import os, re, sys, subprocess, shutil

out = sys.argv[1]
dev_dir = os.path.join(out, "devices")
lines = ["=== camera-probe summary ==="]

def node_name(fname):
    # strip .txt → video0
    return fname[:-4] if fname.endswith(".txt") else fname

def read_dump(name):
    path = os.path.join(dev_dir, name)
    return open(path, errors="replace").read() if os.path.exists(path) else ""

usb_capture = []  # /dev/videoN with uvcvideo + Video Capture formats
meta_only = []
encode_candidates = []
decode_node = isp_node = image_encode = ""

for fname in sorted(os.listdir(dev_dir)) if os.path.isdir(dev_dir) else []:
    if not fname.endswith(".txt"):
        continue
    body = read_dump(fname)
    base = node_name(fname)  # video0
    node = f"/dev/{base}"
    driver = ""
    m = re.search(r"Driver name\s*:\s*(\S+)", body)
    if m:
        driver = m.group(1).strip()
    card = ""
    m = re.search(r"Card type\s*:\s*(.+)", body)
    if m:
        card = m.group(1).strip()
    card_l = card.lower()
    has_video_capture = bool(re.search(r"Type:\s*Video Capture", body, re.I))
    has_pixfmt = bool(re.search(r"Pixel Format", body))
    # formats on this node
    has_h264 = bool(re.search(r"\bH264\b|H\.264|'H264'", body, re.I))
    has_mjpeg = bool(re.search(r"\bMJPG\b|MJPEG|'MJPG'", body, re.I))
    has_yuyv = bool(re.search(r"\bYUYV\b|YUY2|'YUYV'", body, re.I))
    has_bitrate = bool(re.search(r"\bvideo_bitrate\b", body))

    if driver == "uvcvideo":
        if has_video_capture and has_pixfmt and (has_h264 or has_mjpeg or has_yuyv):
            usb_capture.append({
                "node": node, "card": card, "h264": has_h264, "mjpeg": has_mjpeg, "yuyv": has_yuyv,
            })
        else:
            meta_only.append(node)

    # bcm2835 / codec roles — never treat JPEG *image* encoder as video encoder
    if "image" in card_l and "encode" in card_l:
        image_encode = node
        continue
    if has_bitrate and ("encode" in card_l or "h264" in card_l or driver.startswith("bcm2835")):
        # Prefer nodes that look like video H.264 encode
        if "jpeg" in card_l and "decode" not in card_l and "h264" not in card_l:
            image_encode = image_encode or node
        else:
            encode_candidates.append((node, card, driver, has_bitrate))
    if "decode" in card_l and "jpeg" not in card_l:
        decode_node = decode_node or node
    if "isp" in card_l:
        isp_node = node

# Pick encode node: prefer /dev/video11 with video_bitrate, else first video encode candidate
encode_node = ""
for node, card, driver, _ in encode_candidates:
    if node == "/dev/video11":
        encode_node = node
        break
if not encode_node and encode_candidates:
    encode_node = encode_candidates[0][0]

# formats_* ONLY from USB capture camera nodes
fmt_h264 = any(c["h264"] for c in usb_capture)
fmt_mjpeg = any(c["mjpeg"] for c in usb_capture)
fmt_yuyv = any(c["yuyv"] for c in usb_capture)

lines.append(f"usb_camera_nodes={[c['node'] for c in usb_capture] or 'NONE_FOUND'}")
lines.append(f"usb_metadata_only_nodes={meta_only or 'NONE'}")
lines.append(f"formats_h264={fmt_h264}")
lines.append(f"formats_mjpeg={fmt_mjpeg}")
lines.append(f"formats_yuyv={fmt_yuyv}")
lines.append(f"video_encode_node={encode_node or 'UNKNOWN'}")
lines.append(f"jpeg_image_encode_node={image_encode or 'NONE'}  # NOT for video")
lines.append(f"heuristic_decode_node={decode_node or 'UNKNOWN'}")
lines.append(f"heuristic_isp_node={isp_node or 'UNKNOWN'}")
for c in usb_capture:
    lines.append(f"camera_detail {c['node']} card={c['card']!r} h264={c['h264']} mjpeg={c['mjpeg']} yuyv={c['yuyv']}")
for node, card, driver, _ in encode_candidates:
    lines.append(f"encode_candidate {node} card={card!r} driver={driver}")

# Measured camera fps (8 s) on first USB capture node with MJPEG or H264.
# fpsdisplaysink -v logs "current: N.NN, average: N.NN" (not "fps:").
measured = "n/a"
cam = usb_capture[0]["node"] if usb_capture else ""
if cam and shutil.which("gst-launch-1.0"):
    log = os.path.join(out, "camera-fps.log")
    if usb_capture and usb_capture[0]["h264"] and not usb_capture[0]["mjpeg"]:
        pipe = [
            "gst-launch-1.0", "-v",
            "v4l2src", f"device={cam}", "!",
            "video/x-h264,width=1280,height=720,framerate=30/1", "!",
            "h264parse", "!",
            "fpsdisplaysink", "video-sink=fakesink",
            "text-overlay=false", "sync=false", "signal-fps-measurements=true",
        ]
    else:
        pipe = [
            "gst-launch-1.0", "-v",
            "v4l2src", f"device={cam}", "!",
            "image/jpeg,width=1280,height=720,framerate=30/1", "!",
            "jpegdec", "!",
            "fpsdisplaysink", "video-sink=fakesink",
            "text-overlay=false", "sync=false", "signal-fps-measurements=true",
        ]
    try:
        with open(log, "w") as lf:
            p = subprocess.Popen(
                pipe, stdout=lf, stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            try:
                p.wait(timeout=8)
            except subprocess.TimeoutExpired:
                import signal as _signal
                try:
                    os.killpg(p.pid, _signal.SIGINT)
                except ProcessLookupError:
                    p.send_signal(2)
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(p.pid, _signal.SIGKILL)
                    except ProcessLookupError:
                        p.kill()
                    p.wait(timeout=2)
        # Ensure log is fully flushed/readable
        text = open(log, errors="replace").read()
        vals = [float(x) for x in re.findall(r"current:\s*([0-9.]+)", text)]
        if not vals:
            vals = [float(x) for x in re.findall(r"average:\s*([0-9.]+)", text)]
        if not vals:
            vals = [float(x) for x in re.findall(r"fps:\s*([0-9.]+)", text)]
        if vals:
            measured = f"{sum(vals)/len(vals):.2f}"
            lines.append(f"camera_fps_measured_avg={measured} (8s fpsdisplaysink on {cam})")
            lines.append(f"camera_fps_measured_min={min(vals):.2f}")
            lines.append(f"camera_fps_measured_max={max(vals):.2f}")
        else:
            lines.append("camera_fps_measured_avg=n/a (no fps lines in log)")
            lines.append(f"camera_fps_log_bytes={len(text)}")
    except Exception as e:
        lines.append(f"camera_fps_measured_avg=n/a error={e}")
else:
    lines.append("camera_fps_measured_avg=n/a")

lines.append("")
lines.append("expected_pi_codec_nodes=/dev/video10(decode),/dev/video11(h264 encode),/dev/video12(isp) — VERIFY")
lines.append("See devices/*.txt for full dumps.")
path = os.path.join(out, "summary.txt")
open(path, "w").write("\n".join(lines) + "\n")
print("\n".join(lines))
PY

ENC_CTRLS=(video_bitrate video_bitrate_mode h264_i_frame_period repeat_sequence_header h264_profile h264_level)
{
  echo "=== encoder controls ==="
  candidates=()
  [[ -e /dev/video11 ]] && candidates+=(/dev/video11)
  if [[ -d "${OUT}/devices" ]]; then
    while IFS= read -r f; do
      if grep -q "video_bitrate" "$f" 2>/dev/null; then
        base="$(basename "$f" .txt)"
        candidates+=("/dev/${base}")
      fi
    done < <(find "${OUT}/devices" -type f -name 'video*.txt' | sort)
  fi
  seen=""
  for node in "${candidates[@]+"${candidates[@]}"}"; do
    case " $seen " in *" $node "*) continue ;; esac
    seen+=" $node"
    echo "----- ${node} -----"
    if command -v v4l2-ctl >/dev/null 2>&1; then
      for c in "${ENC_CTRLS[@]}"; do
        v4l2-ctl -d "$node" --get-ctrl="$c" 2>&1 || echo "${c}: unavailable"
      done
      v4l2-ctl -d "$node" --list-ctrls-menus 2>&1 | grep -E "video_bitrate|h264_|repeat_sequence" || true
    fi
  done
} >"${OUT}/encoder-controls.txt"

echo "==> done. Send back: ${OUT}/ (especially summary.txt)"
echo "${OUT}"
