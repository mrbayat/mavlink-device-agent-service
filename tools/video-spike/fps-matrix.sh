#!/usr/bin/env bash
# Phase 0 — one-factor-at-a-time fps matrix vs baseline (isolates CBR / caps / tee impact).
# Permanent version of the ad-hoc test that showed video_bitrate_mode=1 halves fps.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/pipelines.sh disable=SC1091
source "${SCRIPT_DIR}/lib/pipelines.sh"

OUT_ROOT="${OUT_ROOT:-${SCRIPT_DIR}/out}"
CAMERA_DEV="${CAMERA_DEV:-/dev/video0}"
ENCODE_DEV="${ENCODE_DEV:-/dev/video11}"
DURATION="${DURATION:-15}"
WIDTH=1280
HEIGHT=720
FPS=30
BITRATE=2500000
CHECK_ONLY=0

usage() {
  cat <<'EOF'
Usage: fps-matrix.sh [options]

  --check          Report missing tools and exit.
  --camera DEV     USB camera (default /dev/video0)
  --encode DEV     Encode node (default /dev/video11; informational)
  --duration SEC   Seconds per variant (default 15)
  --out DIR        Output root

Runs mjpeg-hw variants one factor at a time vs baseline (VBR mode=0, GOP=20).
Prints: name | avg_fps | first_error_line
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --camera) CAMERA_DEV="$2"; shift 2 ;;
    --encode) ENCODE_DEV="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --out) OUT_ROOT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

REQUIRED_CMDS=(gst-launch-1.0)
MISSING=()
for cmd in "${REQUIRED_CMDS[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "missing: ${MISSING[*]}"
  [[ "$CHECK_ONLY" -eq 1 ]] && exit 1
  exit 1
fi
[[ "$CHECK_ONLY" -eq 1 ]] && { echo "ok"; exit 0; }

spike_install_cleanup_trap

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT_ROOT}/fps-matrix-${TS}"
mkdir -p "$OUT/logs" /dev/shm
CSV="${OUT}/results.csv"
echo "name,avg_fps,min_fps,first_error" >"$CSV"

avg_fps_from_log() {
  grep -oE 'fps:[[:space:]]*[0-9.]+' "$1" 2>/dev/null | awk '
    BEGIN { n=0; sum=0; min=-1 }
    { v=$2+0; sum+=v; n++; if (min<0||v<min) min=v }
    END { if (n==0) print "n/a n/a"; else printf "%.2f %.2f\n", sum/n, min }
  ' || echo "n/a n/a"
}

first_error_from_log() {
  grep -iE 'ERROR|not-negotiated|failed|Could not' "$1" 2>/dev/null | head -n1 | tr ',' ';' || true
}

run_variant() {
  local name="$1"
  shift
  # Remaining args = gst-launch element chain (after gst-launch-1.0 -v)
  local log="${OUT}/logs/${name}.log"
  local sink="/dev/shm/mavlink-fps-matrix-${name}.ts"
  rm -f "$sink"

  echo "==> ${name}"
  set +e
  # No -e. "$@" is the pipeline; sink path substituted via env in caller.
  gst-launch-1.0 -v "$@" >"$log" 2>&1 &
  local pid=$!
  set -e
  spike_track_pid "$pid"

  local t=0
  while [[ $t -lt $DURATION ]]; do
    sleep 1
    t=$((t + 1))
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
  done
  gst_stop_pid "$pid" 5
  spike_untrack_pid "$pid"

  local avg min err
  read -r avg min <<<"$(avg_fps_from_log "$log")"
  err="$(first_error_from_log "$log")"
  [[ -z "$err" ]] && err="-"
  printf '%s\n' "${name},${avg},${min},\"${err}\"" >>"$CSV"
  printf '%-28s  avg_fps=%-8s  err=%s\n' "$name" "$avg" "$err"
  rm -f "$sink"
}

# Common fragments
SRC=(v4l2src "device=${CAMERA_DEV}" ! "image/jpeg,width=${WIDTH},height=${HEIGHT},framerate=${FPS}/1" ! v4l2jpegdec)
H264_CAPS='video/x-h264,profile=constrained-baseline,level=(string)4'
CTRL_VBR="controls,video_bitrate=${BITRATE},video_bitrate_mode=0,h264_i_frame_period=20,repeat_sequence_header=1"
CTRL_CBR="controls,video_bitrate=${BITRATE},video_bitrate_mode=1,h264_i_frame_period=20,repeat_sequence_header=1"
CTRL_VBR_GOP60="controls,video_bitrate=${BITRATE},video_bitrate_mode=0,h264_i_frame_period=60,repeat_sequence_header=1"
CTRL_VBR_NO_GOP="controls,video_bitrate=${BITRATE},video_bitrate_mode=0,repeat_sequence_header=1"

SINK_FAKE=(fpsdisplaysink video-sink=fakesink text-overlay=false sync=false signal-fps-measurements=true)

echo "=== fps-matrix camera=${CAMERA_DEV} encode=${ENCODE_DEV} duration=${DURATION}s ==="
echo "baseline = VBR mode=0, GOP=20, no tee, no mpegtsmux, no dmabuf, no profile/level caps"
echo

# 0) camera-only (decode to display) — upper bound
run_variant "00_camera_jpegdec" \
  "${SRC[@]}" ! "${SINK_FAKE[@]}"

# 1) baseline encode
run_variant "01_baseline_vbr" \
  "${SRC[@]}" ! v4l2h264enc "extra-controls=${CTRL_VBR}" ! h264parse ! "${SINK_FAKE[@]}"

# 2) CBR only (known fps killer)
run_variant "02_cbr_mode1" \
  "${SRC[@]}" ! v4l2h264enc "extra-controls=${CTRL_CBR}" ! h264parse ! "${SINK_FAKE[@]}"

# 3) profile/level caps
run_variant "03_vbr_plus_caps" \
  "${SRC[@]}" ! v4l2h264enc "extra-controls=${CTRL_VBR}" ! "${H264_CAPS}" ! h264parse ! "${SINK_FAKE[@]}"

# 4) dmabuf-import
run_variant "04_vbr_dmabuf" \
  "${SRC[@]}" ! v4l2h264enc output-io-mode=dmabuf-import "extra-controls=${CTRL_VBR}" ! h264parse ! "${SINK_FAKE[@]}"

# 5) io-mode=mmap on src
run_variant "05_vbr_src_mmap" \
  v4l2src "device=${CAMERA_DEV}" io-mode=mmap ! "image/jpeg,width=${WIDTH},height=${HEIGHT},framerate=${FPS}/1" ! \
  v4l2jpegdec ! v4l2h264enc "extra-controls=${CTRL_VBR}" ! h264parse ! "${SINK_FAKE[@]}"

# 6) tee + mpegtsmux + filesink (full bench shape, minus second fps branch complexity)
run_variant "06_vbr_tee_mpegts" \
  "${SRC[@]}" ! v4l2h264enc "extra-controls=${CTRL_VBR}" ! h264parse ! \
  tee name=t \
  t. ! queue max-size-buffers=0 max-size-time=0 max-size-bytes=0 ! \
  mpegtsmux alignment=7 ! filesink "location=/dev/shm/mavlink-fps-matrix-06.ts" \
  t. ! queue max-size-buffers=0 max-size-time=0 max-size-bytes=0 ! "${SINK_FAKE[@]}"

# 7) GOP period 60
run_variant "07_vbr_gop60" \
  "${SRC[@]}" ! v4l2h264enc "extra-controls=${CTRL_VBR_GOP60}" ! h264parse ! "${SINK_FAKE[@]}"

# 8) no h264_i_frame_period in controls
run_variant "08_vbr_no_gop_ctrl" \
  "${SRC[@]}" ! v4l2h264enc "extra-controls=${CTRL_VBR_NO_GOP}" ! h264parse ! "${SINK_FAKE[@]}"

echo
echo "==> results: ${CSV}"
column -s, -t "${CSV}" 2>/dev/null || cat "${CSV}"
echo "${OUT}"
