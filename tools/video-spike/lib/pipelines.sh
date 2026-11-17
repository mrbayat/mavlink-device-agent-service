#!/usr/bin/env bash
# Shared GStreamer pipeline fragments for Phase 0 video spike scripts.
# Sourced only — do not execute directly.
# shellcheck shell=bash

# VBR only: CBR (video_bitrate_mode=1) halves fps on bcm2835-codec (measured 20.6 → 10.6).
# GOP ≈ 1 s at ~20 fps camera rate → h264_i_frame_period=20.

# build_h264_encode_args PROFILE WIDTH HEIGHT FPS BITRATE_BPS CAMERA_DEV VARIANT
# VARIANT: "dmabuf" | "default" (dmabuf optional; default preferred)
# Sets global array GST_ENCODE_ARGS ending after h264parse.
build_h264_encode_args() {
  local profile="$1" w="$2" h="$3" fps="$4" bitrate="$5" camera="$6" variant="${7:-default}"
  local enc_ctrl="controls,video_bitrate=${bitrate},video_bitrate_mode=0,h264_i_frame_period=20,repeat_sequence_header=1"
  local h264_caps="video/x-h264,profile=constrained-baseline,level=(string)4"
  GST_ENCODE_ARGS=()
  case "$profile" in
    h264-passthrough)
      GST_ENCODE_ARGS=(
        v4l2src "device=${camera}"
        ! "video/x-h264,width=${w},height=${h},framerate=${fps}/1"
        ! h264parse config-interval=-1
      )
      ;;
    mjpeg-hw)
      if [[ "$variant" == "dmabuf" ]]; then
        GST_ENCODE_ARGS=(
          v4l2src "device=${camera}"
          ! "image/jpeg,width=${w},height=${h},framerate=${fps}/1"
          ! v4l2jpegdec
          ! v4l2h264enc output-io-mode=dmabuf-import "extra-controls=${enc_ctrl}"
          ! "${h264_caps}"
          ! h264parse config-interval=-1
        )
      else
        GST_ENCODE_ARGS=(
          v4l2src "device=${camera}"
          ! "image/jpeg,width=${w},height=${h},framerate=${fps}/1"
          ! v4l2jpegdec
          ! v4l2h264enc "extra-controls=${enc_ctrl}"
          ! "${h264_caps}"
          ! h264parse config-interval=-1
        )
      fi
      ;;
    mjpeg-sw)
      GST_ENCODE_ARGS=(
        v4l2src "device=${camera}"
        ! "image/jpeg,width=${w},height=${h},framerate=${fps}/1"
        ! jpegdec
        ! v4l2convert
        ! "video/x-raw,format=NV12"
        ! v4l2h264enc "extra-controls=${enc_ctrl}"
        ! "${h264_caps}"
        ! h264parse config-interval=-1
      )
      ;;
    raw-lowres)
      GST_ENCODE_ARGS=(
        v4l2src "device=${camera}"
        ! "video/x-raw,format=YUY2,width=${w},height=${h},framerate=${fps}/1"
        ! v4l2convert
        ! "video/x-raw,format=NV12"
        ! v4l2h264enc "extra-controls=${enc_ctrl}"
        ! "${h264_caps}"
        ! h264parse config-interval=-1
      )
      ;;
    *)
      echo "unknown profile: ${profile}" >&2
      return 2
      ;;
  esac
}

# MODE: "bench" | "filesink" | "fdsink"
build_pipeline_args() {
  local profile="$1" w="$2" h="$3" fps="$4" bitrate="$5" camera="$6" variant="$7" mode="$8" sink_arg="${9:-}"
  build_h264_encode_args "$profile" "$w" "$h" "$fps" "$bitrate" "$camera" "$variant" || return $?
  GST_ARGS=("${GST_ENCODE_ARGS[@]}")
  case "$mode" in
    bench)
      GST_ARGS+=(
        ! tee name=t
        t. ! queue max-size-buffers=0 max-size-time=0 max-size-bytes=0
        ! mpegtsmux alignment=7
        ! filesink "location=${sink_arg}"
        t. ! queue max-size-buffers=0 max-size-time=0 max-size-bytes=0
        ! fpsdisplaysink video-sink=fakesink text-overlay=false sync=false signal-fps-measurements=true
      )
      ;;
    filesink)
      GST_ARGS+=(
        ! mpegtsmux alignment=7
        ! filesink "location=${sink_arg}"
      )
      ;;
    fdsink)
      GST_ARGS+=(
        ! mpegtsmux alignment=7
        ! fdsink fd=1
      )
      ;;
    *)
      echo "unknown pipeline mode: ${mode}" >&2
      return 2
      ;;
  esac
}

default_bitrate_for_res() {
  local w="$1"
  if [[ "$w" -le 640 ]]; then
    echo 1200000
  else
    echo 2500000
  fi
}

parse_res() {
  local res="$1"
  local rest="${res#*x}"
  # shellcheck disable=SC2034
  PARSE_W="${res%%x*}"
  # shellcheck disable=SC2034
  PARSE_H="${rest%%@*}"
  # shellcheck disable=SC2034
  PARSE_FPS="${rest#*@}"
}

# gst_stop_pid PID [TIMEOUT_SEC]
# SIGINT, wait up to TIMEOUT (default 5), then SIGKILL. Never hangs on EOS/-e.
gst_stop_pid() {
  local pid="$1"
  local timeout="${2:-5}"
  local i=0
  [[ -z "$pid" ]] && return 0
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    return 0
  fi
  kill -INT "$pid" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null && [[ $i -lt $timeout ]]; do
    sleep 1
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "gst_stop_pid: SIGKILL pid=${pid} after ${timeout}s" >&2
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
}

# discover_camera_resolutions CAMERA_DEV
# Prints lines WxH@FPS for Video Capture formats (MJPG/H264/YUYV) from v4l2-ctl.
# Handles Discrete + Interval Discrete "(30.000 fps)" and Stepwise "(30.000-30.000 fps)".
discover_camera_resolutions() {
  local cam="$1"
  v4l2-ctl -d "$cam" --list-formats-ext 2>/dev/null | python3 -c '
import re, sys
fmt = ""
w = h = 0
seen = set()
for line in sys.stdin:
    # v4l2-ctl may say "Pixel Format" or "[0]: '\''MJPG'\'' (Motion-JPEG...)"
    if "Pixel Format" in line or re.search(r"\[\d+\]:\s*'\''", line):
        if re.search(r"MJPG|MJPEG", line, re.I):
            fmt = "MJPG"
        elif re.search(r"H264|H\.264", line, re.I):
            fmt = "H264"
        elif re.search(r"YUYV|YUY2", line, re.I):
            fmt = "YUYV"
        else:
            if "Pixel Format" in line or re.search(r"\[\d+\]:", line):
                fmt = ""
        # do not continue: size may be on later lines
    m = re.search(r"Size:\s*Discrete\s+(\d+)x(\d+)", line)
    if m:
        w, h = int(m.group(1)), int(m.group(2))
        continue
    # Stepwise: (30.000-30.000 fps)  or Discrete: (30.000 fps)
    m = re.search(r"\(([\d.]+)(?:\s*-\s*([\d.]+))?\s*fps\)", line, re.I)
    if m and fmt and w > 0:
        fps = max(1, int(round(float(m.group(1)))))
        key = f"{w}x{h}@{fps}"
        if key not in seen:
            seen.add(key)
            print(key)
' | sort -u
}

# Path to the Python pipeline runner (ARCHITECTURE §5.2).
video_runner_path() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  echo "${here}/../runner/video-pipeline-runner.py"
}

# Track background children so EXIT/INT/TERM can always free the camera.
# shellcheck disable=SC2034
SPIKE_CHILD_PIDS=()

spike_track_pid() {
  local pid="$1"
  [[ -n "$pid" ]] || return 0
  SPIKE_CHILD_PIDS+=("$pid")
}

spike_untrack_pid() {
  local pid="$1" out=() p
  for p in "${SPIKE_CHILD_PIDS[@]+"${SPIKE_CHILD_PIDS[@]}"}"; do
    [[ "$p" == "$pid" ]] && continue
    out+=("$p")
  done
  SPIKE_CHILD_PIDS=("${out[@]+"${out[@]}"}")
}

spike_cleanup_children() {
  local pid
  for pid in "${SPIKE_CHILD_PIDS[@]+"${SPIKE_CHILD_PIDS[@]}"}"; do
    gst_stop_pid "$pid" 5
  done
  SPIKE_CHILD_PIDS=()
}

# Install once per script: INT→5s→KILL all tracked children on EXIT/INT/TERM.
spike_install_cleanup_trap() {
  # shellcheck disable=SC2317,SC2329
  _spike_on_exit() {
    spike_cleanup_children
  }
  trap '_spike_on_exit' EXIT INT TERM
}
