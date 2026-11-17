#!/usr/bin/env bash
# Phase 0 D3 — benchmark profiles. Production path (mjpeg-hw) uses the Python runner.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/pipelines.sh disable=SC1091
source "${SCRIPT_DIR}/lib/pipelines.sh"

OUT_ROOT="${OUT_ROOT:-${SCRIPT_DIR}/out}"
DURATION=60
COOLDOWN=20
CAMERA_DEV="${CAMERA_DEV:-/dev/video0}"
ENCODE_DEV="${ENCODE_DEV:-/dev/video11}"
ONLY_PROFILE=""
ONLY_RES=""
CHECK_ONLY=0
RUNNER="${RUNNER:-$(video_runner_path)}"
BENCH_HAD_ERROR=0
spike_install_cleanup_trap

usage() {
  cat <<'EOF'
Usage: pipeline-bench.sh [options]

  --check              Report missing tools / packages and exit.
  --profile NAME       Run only one profile: h264-passthrough|mjpeg-hw|mjpeg-sw|raw-lowres
  --res WxH@FPS        Run only one resolution (default: discover from camera)
  --camera DEV         USB camera node (default /dev/video0)
  --encode DEV         V4L2 encode node (default /dev/video11)
  --duration SEC       Seconds per run (default 60)
  --cooldown SEC       Cool-down between runs (default 20)
  --runner PATH        video-pipeline-runner.py (used for mjpeg-hw)
  --out DIR            Output root (default ./out)

mjpeg-hw uses the runner (ARCHITECTURE §5.2). Resolutions come from the camera.
Every case writes a CSV data or SKIP/ERROR row. Non-zero exit if any ERROR.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --profile) ONLY_PROFILE="$2"; shift 2 ;;
    --res) ONLY_RES="$2"; shift 2 ;;
    --camera) CAMERA_DEV="$2"; shift 2 ;;
    --encode) ENCODE_DEV="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --cooldown) COOLDOWN="$2"; shift 2 ;;
    --runner) RUNNER="$2"; shift 2 ;;
    --out) OUT_ROOT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

REQUIRED_PKGS=(
  v4l-utils gstreamer1.0-tools gstreamer1.0-plugins-base
  gstreamer1.0-plugins-good gstreamer1.0-plugins-bad
  python3-gi gir1.2-gstreamer-1.0 gir1.2-gst-plugins-base-1.0
)
REQUIRED_CMDS=(v4l2-ctl gst-launch-1.0 gst-inspect-1.0 python3)

echo "==> pipeline-bench: checking prerequisites"
MISSING=()
for cmd in "${REQUIRED_CMDS[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
if ! python3 -c "import gi; gi.require_version('Gst','1.0'); from gi.repository import Gst" 2>/dev/null; then
  MISSING+=("python3-gi/Gst")
fi
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "missing: ${MISSING[*]}"
  echo "suggested apt: ${REQUIRED_PKGS[*]}"
  exit 1
fi
[[ "$CHECK_ONLY" -eq 1 ]] && { echo "ok"; exit 0; }

have_elem() { gst-inspect-1.0 "$1" >/dev/null 2>&1; }

camera_supports() {
  local fmt="$1"
  v4l2-ctl -d "$CAMERA_DEV" --list-formats-ext 2>/dev/null | grep -qiE "$fmt" || return 1
  return 0
}

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT_ROOT}/pipeline-bench-${TS}"
mkdir -p "$OUT/logs" /dev/shm
CSV="${OUT}/results.csv"
echo "profile,resolution,fps_target,variant,skipped,skip_reason,encoded_fps_avg,encoded_fps_min,camera_fps,cpu_avg_pct,cpu_max_pct,rss_avg_kb,rss_max_kb,bitrate_avg_bps,bitrate_p95_bps,bitrate_max_bps,elapsed_s,temp_start,temp_end,throttled_start,throttled_end,errors,errors_detail" >"$CSV"

PROFILES=(h264-passthrough mjpeg-hw mjpeg-sw raw-lowres)

mapfile -t RESOLUTIONS < <(discover_camera_resolutions "$CAMERA_DEV" || true)
if [[ ${#RESOLUTIONS[@]} -eq 0 ]]; then
  echo "warn: no camera resolutions discovered from ${CAMERA_DEV}; falling back to 1280x720@30" >&2
  RESOLUTIONS=(1280x720@30)
fi
echo "==> camera resolutions: ${RESOLUTIONS[*]}"

cpu_sample() {
  awk '/^cpu /{print $2+$3+$4+$6+$7,$5,$2+$3+$4+$5+$6+$7+$8+$9+$10}' /proc/stat
}

proc_cpu_ticks() {
  local pid="$1"
  awk '{print $14+$15}' "/proc/${pid}/stat" 2>/dev/null || echo 0
}

proc_rss_kb() {
  local pid="$1"
  awk '/^VmRSS:/{print $2}' "/proc/${pid}/status" 2>/dev/null || echo 0
}

bitrate_stats_from_series() {
  sort -n | awk '
    BEGIN { n=0 }
    {
      v=$1+0
      a[n++]=v
      sum+=v
      if (n==1 || v>max) max=v
    }
    END {
      if (n==0) { print "0 0 0"; exit }
      avg=sum/n
      idx=int((n-1)*0.95)
      if (idx<0) idx=0
      if (idx>=n) idx=n-1
      printf "%.0f %.0f %.0f\n", avg, a[idx], max
    }
  '
}

hz="$(getconf CLK_TCK 2>/dev/null || echo 100)"
NEED_COOLDOWN=0

csv_escape() {
  # CSV field: quote and double internal quotes
  python3 -c 'import sys; s=sys.argv[1].replace("\"","\"\""); print("\""+s+"\"")' "$1"
}

# Real GStreamer ERROR lines only (not "failed"/"not-negotiated" noise in -v logs).
extract_gst_errors() {
  local log="$1"
  python3 - "$log" <<'PY' || true
import re, sys
path = sys.argv[1]
try:
    text = open(path, errors="replace").read().splitlines()
except OSError:
    print("")
    raise SystemExit
pat = re.compile(r"^(ERROR:|ERROR from element)", re.I)
lines = [ln.strip() for ln in text if pat.search(ln)]
# Also classic gst-launch "ERROR from element /Gst...:" mid-line after prefix
if not lines:
    pat2 = re.compile(r"ERROR from element ", re.I)
    lines = [ln.strip() for ln in text if pat2.search(ln)]
print(" | ".join(lines[:8]))
PY
}

extract_runner_errors() {
  local events="$1"
  python3 - "$events" <<'PY' || true
import json, sys
msgs = []
for line in open(sys.argv[1], errors="replace"):
    try:
        o = json.loads(line)
    except json.JSONDecodeError:
        continue
    if o.get("event") == "error":
        m = str(o.get("msg", ""))
        msgs.append(m.replace("|", ";")[:240])
print(" | ".join(msgs[:8]))
PY
}

csv_error_row() {
  local profile="$1" w="$2" h="$3" fps="$4" variant="$5" reason="$6"
  local detail
  detail="$(csv_escape "${reason}")"
  echo "${profile},${w}x${h},${fps},${variant},no,\"ERROR: ${reason}\",,,,,,,,,,,,,,,,yes,${detail}" >>"$CSV"
  BENCH_HAD_ERROR=1
  echo "ERROR ${profile} ${w}x${h}@${fps}: ${reason}" >&2
}

probe_camera_fps() {
  local profile="$1" w="$2" h="$3" fps="$4" fps_log="$5"
  set +e
  case "$profile" in
    h264-passthrough)
      gst-launch-1.0 -v \
        v4l2src "device=${CAMERA_DEV}" ! "video/x-h264,width=${w},height=${h},framerate=${fps}/1" ! \
        h264parse ! fpsdisplaysink video-sink=fakesink text-overlay=false sync=false signal-fps-measurements=true \
        >"$fps_log" 2>&1 &
      ;;
    mjpeg-hw|mjpeg-sw)
      gst-launch-1.0 -v \
        v4l2src "device=${CAMERA_DEV}" ! "image/jpeg,width=${w},height=${h},framerate=${fps}/1" ! \
        jpegdec ! fpsdisplaysink video-sink=fakesink text-overlay=false sync=false signal-fps-measurements=true \
        >"$fps_log" 2>&1 &
      ;;
    raw-lowres)
      gst-launch-1.0 -v \
        v4l2src "device=${CAMERA_DEV}" ! "video/x-raw,format=YUY2,width=${w},height=${h},framerate=${fps}/1" ! \
        fpsdisplaysink video-sink=fakesink text-overlay=false sync=false signal-fps-measurements=true \
        >"$fps_log" 2>&1 &
      ;;
  esac
  local pid=$!
  spike_track_pid "$pid"
  sleep 8
  gst_stop_pid "$pid" 5
  spike_untrack_pid "$pid"
  set -e
  # fpsdisplaysink -v: "current: 20.60, average: 20.55" (not "fps:")
  local cam
  cam="$(python3 - "$fps_log" <<'PY' || true
import re, sys
text = open(sys.argv[1], errors="replace").read()
vals = [float(x) for x in re.findall(r"current:\s*([0-9.]+)", text)]
if not vals:
    vals = [float(x) for x in re.findall(r"fps:\s*([0-9.]+)", text)]
if not vals:
    vals = [float(x) for x in re.findall(r"average:\s*([0-9.]+)", text)]
print(f"{sum(vals)/len(vals):.2f}" if vals else "n/a")
PY
)"
  echo "${cam:-n/a}"
}

run_runner_bench() {
  local w="$1" h="$2" fps="$3" bitrate="$4" camera_fps="$5"
  local profile="mjpeg-hw" variant="runner"
  local tag="${profile}_${w}x${h}@${fps}_${variant}"
  local events="${OUT}/logs/${tag}.events.jsonl"
  local series="${OUT}/logs/${tag}.bitrate_per_sec.csv"
  local sink_file="/dev/shm/mavlink-video-bench-${tag}.ts"
  local cmd_fifo="/dev/shm/mavlink-video-bench-${tag}.fifo"
  rm -f "$sink_file" "$cmd_fifo"
  mkfifo "$cmd_fifo"
  echo "t_sec,file_bytes,delta_bytes,bits_per_sec" >"$series"

  if [[ "$NEED_COOLDOWN" -eq 1 ]]; then
    echo "==> cool-down ${COOLDOWN}s before ${tag}"
    sleep "$COOLDOWN"
  fi
  NEED_COOLDOWN=1

  local temp_start throttled_start temp_end throttled_end
  temp_start="$(vcgencmd measure_temp 2>/dev/null || echo n/a)"
  throttled_start="$(vcgencmd get_throttled 2>/dev/null || echo n/a)"
  echo "==> case ${tag} temp_start=${temp_start} (runner)"

  if [[ ! -f "$RUNNER" ]]; then
    csv_error_row "$profile" "$w" "$h" "$fps" "$variant" "runner missing: ${RUNNER}"
    rm -f "$cmd_fifo"
    return 1
  fi

  local t0 t1 elapsed_s
  t0="$(date +%s)"
  set +e
  python3 "$RUNNER" \
    --camera "$CAMERA_DEV" \
    --width "$w" \
    --height "$h" \
    --fps "$fps" \
    --bitrate "$bitrate" \
    --gop 20 \
    <"$cmd_fifo" >"$sink_file" 2>"$events" &
  local gst_pid=$!
  set -e
  spike_track_pid "$gst_pid"
  exec 4>"$cmd_fifo"

  local started=0
  for _ in $(seq 1 20); do
    if grep -q '"event":"started"' "$events" 2>/dev/null; then
      started=1
      break
    fi
    kill -0 "$gst_pid" 2>/dev/null || break
    sleep 0.5
  done
  if [[ "$started" -ne 1 ]]; then
    exec 4>&- || true
    gst_stop_pid "$gst_pid" 5
    rm -f "$cmd_fifo" "$sink_file"
    csv_error_row "$profile" "$w" "$h" "$fps" "$variant" "runner failed to start"
    return 1
  fi

  local t=0 cpu_sum=0 cpu_max=0 rss_sum=0 rss_max=0 samples=0
  local prev_proc=0 prev_tot=0 prev_bytes=0
  read -r _ _ prev_tot <<<"$(cpu_sample)" || true
  prev_proc="$(proc_cpu_ticks "$gst_pid")"

  while [[ $t -lt $DURATION ]]; do
    sleep 1
    t=$((t + 1))
    if ! kill -0 "$gst_pid" 2>/dev/null; then
      echo "runner exited early at t=${t}s" >>"$events"
      break
    fi
    local cur_proc=0 cur_tot=0
    cur_proc="$(proc_cpu_ticks "$gst_pid")"
    read -r _ _ cur_tot <<<"$(cpu_sample)" || true
    local dproc=$((cur_proc - prev_proc))
    local dtot=$((cur_tot - prev_tot))
    local pct=0
    if [[ "$dtot" -gt 0 ]]; then
      pct=$(awk -v d="$dproc" -v hz="$hz" 'BEGIN{printf "%.1f", (d/hz)*100}')
    fi
    cpu_sum=$(awk -v a="$cpu_sum" -v b="$pct" 'BEGIN{print a+b}')
    cpu_max=$(awk -v a="$cpu_max" -v b="$pct" 'BEGIN{print (b>a)?b:a}')
    local rss
    rss="$(proc_rss_kb "$gst_pid")"
    rss=${rss:-0}
    rss_sum=$((rss_sum + rss))
    [[ "$rss" -gt "$rss_max" ]] && rss_max=$rss
    samples=$((samples + 1))
    prev_proc=$cur_proc
    prev_tot=$cur_tot

    local bytes=0 delta bps
    [[ -f "$sink_file" ]] && bytes=$(wc -c <"$sink_file" | tr -d ' ')
    bytes=${bytes:-0}
    delta=$((bytes - prev_bytes))
    bps=$((delta * 8))
    echo "${t},${bytes},${delta},${bps}" >>"$series"
    prev_bytes=$bytes
  done

  printf '{"cmd":"stop"}\n' >&4 || true
  sleep 1
  gst_stop_pid "$gst_pid" 5
  spike_untrack_pid "$gst_pid"
  exec 4>&- || true
  rm -f "$cmd_fifo"

  t1="$(date +%s)"
  elapsed_s=$((t1 - t0))
  [[ "$elapsed_s" -lt 1 ]] && elapsed_s=1

  temp_end="$(vcgencmd measure_temp 2>/dev/null || echo n/a)"
  throttled_end="$(vcgencmd get_throttled 2>/dev/null || echo n/a)"

  local cpu_avg=0 rss_avg=0
  [[ "$samples" -gt 0 ]] && cpu_avg=$(awk -v s="$cpu_sum" -v n="$samples" 'BEGIN{printf "%.1f", s/n}')
  [[ "$samples" -gt 0 ]] && rss_avg=$((rss_sum / samples))

  local enc_avg enc_min
  read -r enc_avg enc_min <<<"$(python3 - "$events" <<'PY' || echo "n/a n/a"
import json, sys
vals = []
for line in open(sys.argv[1], errors="replace"):
    try:
        o = json.loads(line)
    except json.JSONDecodeError:
        continue
    if o.get("event") == "fps":
        vals.append(float(o.get("value", 0)))
if not vals:
    print("n/a n/a")
else:
    print(f"{sum(vals)/len(vals):.2f} {min(vals):.2f}")
PY
)"

  local br_avg br_p95 br_max
  read -r br_avg br_p95 br_max <<<"$(awk -F, 'NR>1{print $4}' "$series" | bitrate_stats_from_series)"

  local err_flag=no err_detail=""
  err_detail="$(extract_runner_errors "$events")"
  if [[ -n "$err_detail" ]]; then
    err_flag=yes
    BENCH_HAD_ERROR=1
  fi
  local err_detail_csv
  err_detail_csv="$(csv_escape "${err_detail}")"

  echo "${profile},${w}x${h},${fps},${variant},no,\"\",${enc_avg},${enc_min},${camera_fps},${cpu_avg},${cpu_max},${rss_avg},${rss_max},${br_avg},${br_p95},${br_max},${elapsed_s},${temp_start},${temp_end},${throttled_start},${throttled_end},${err_flag},${err_detail_csv}" >>"$CSV"
  rm -f "$sink_file"
  echo "done ${tag}: bitrate_avg=${br_avg} p95=${br_p95} max=${br_max} enc_fps_avg=${enc_avg} errors=${err_flag}"
  [[ "$err_flag" == "yes" ]] && return 1
  return 0
}

run_gst_bench() {
  local profile="$1" w="$2" h="$3" fps="$4" variant="$5" bitrate="$6" camera_fps="$7"
  local tag="${profile}_${w}x${h}@${fps}_${variant}"
  local log="${OUT}/logs/${tag}.log"
  local series="${OUT}/logs/${tag}.bitrate_per_sec.csv"
  local sink_file="/dev/shm/mavlink-video-bench-${tag}.ts"
  rm -f "$sink_file"
  echo "t_sec,file_bytes,delta_bytes,bits_per_sec" >"$series"

  if [[ "$NEED_COOLDOWN" -eq 1 ]]; then
    echo "==> cool-down ${COOLDOWN}s before ${tag}"
    sleep "$COOLDOWN"
  fi
  NEED_COOLDOWN=1

  if ! build_pipeline_args "$profile" "$w" "$h" "$fps" "$bitrate" "$CAMERA_DEV" "$variant" bench "$sink_file"; then
    csv_error_row "$profile" "$w" "$h" "$fps" "$variant" "build_pipeline_args failed"
    return 1
  fi

  local temp_start throttled_start temp_end throttled_end
  temp_start="$(vcgencmd measure_temp 2>/dev/null || echo n/a)"
  throttled_start="$(vcgencmd get_throttled 2>/dev/null || echo n/a)"
  echo "==> case ${tag} temp_start=${temp_start}"

  local t0 t1 elapsed_s
  t0="$(date +%s)"
  set +e
  gst-launch-1.0 -v "${GST_ARGS[@]}" >"$log" 2>&1 &
  local gst_pid=$!
  set -e
  spike_track_pid "$gst_pid"

  local t=0 cpu_sum=0 cpu_max=0 rss_sum=0 rss_max=0 samples=0
  local prev_proc=0 prev_tot=0 prev_bytes=0
  read -r _ _ prev_tot <<<"$(cpu_sample)" || true
  prev_proc="$(proc_cpu_ticks "$gst_pid")"

  while [[ $t -lt $DURATION ]]; do
    sleep 1
    t=$((t + 1))
    if ! kill -0 "$gst_pid" 2>/dev/null; then
      echo "gst-launch exited early at t=${t}s" >>"$log"
      break
    fi
    local cur_proc cur_tot
    cur_proc="$(proc_cpu_ticks "$gst_pid")"
    read -r _ _ cur_tot <<<"$(cpu_sample)" || true
    local dproc=$((cur_proc - prev_proc))
    local dtot=$((cur_tot - prev_tot))
    local pct=0
    if [[ "$dtot" -gt 0 ]]; then
      pct=$(awk -v d="$dproc" -v hz="$hz" 'BEGIN{printf "%.1f", (d/hz)*100}')
    fi
    cpu_sum=$(awk -v a="$cpu_sum" -v b="$pct" 'BEGIN{print a+b}')
    cpu_max=$(awk -v a="$cpu_max" -v b="$pct" 'BEGIN{print (b>a)?b:a}')
    local rss
    rss="$(proc_rss_kb "$gst_pid")"
    rss=${rss:-0}
    rss_sum=$((rss_sum + rss))
    [[ "$rss" -gt "$rss_max" ]] && rss_max=$rss
    samples=$((samples + 1))
    prev_proc=$cur_proc
    prev_tot=$cur_tot

    local bytes=0 delta bps
    [[ -f "$sink_file" ]] && bytes=$(wc -c <"$sink_file" | tr -d ' ')
    bytes=${bytes:-0}
    delta=$((bytes - prev_bytes))
    bps=$((delta * 8))
    echo "${t},${bytes},${delta},${bps}" >>"$series"
    prev_bytes=$bytes
  done

  gst_stop_pid "$gst_pid" 5
  spike_untrack_pid "$gst_pid"
  t1="$(date +%s)"
  elapsed_s=$((t1 - t0))
  [[ "$elapsed_s" -lt 1 ]] && elapsed_s=1

  temp_end="$(vcgencmd measure_temp 2>/dev/null || echo n/a)"
  throttled_end="$(vcgencmd get_throttled 2>/dev/null || echo n/a)"

  local cpu_avg=0 rss_avg=0
  [[ "$samples" -gt 0 ]] && cpu_avg=$(awk -v s="$cpu_sum" -v n="$samples" 'BEGIN{printf "%.1f", s/n}')
  [[ "$samples" -gt 0 ]] && rss_avg=$((rss_sum / samples))

  local enc_avg enc_min
  read -r enc_avg enc_min <<<"$(python3 - "$log" <<'PY' || echo "n/a n/a"
import re, sys
text = open(sys.argv[1], errors="replace").read()
vals = [float(x) for x in re.findall(r"(?:fps:|current:)\s*([0-9.]+)", text)]
if not vals:
    print("n/a n/a")
else:
    print(f"{sum(vals)/len(vals):.2f} {min(vals):.2f}")
PY
)"

  local br_avg br_p95 br_max
  read -r br_avg br_p95 br_max <<<"$(awk -F, 'NR>1{print $4}' "$series" | bitrate_stats_from_series)"

  local err_flag=no err_detail=""
  err_detail="$(extract_gst_errors "$log")"
  if [[ -n "$err_detail" ]]; then
    err_flag=yes
    BENCH_HAD_ERROR=1
  fi
  local err_detail_csv
  err_detail_csv="$(csv_escape "${err_detail}")"

  echo "${profile},${w}x${h},${fps},${variant},no,\"\",${enc_avg},${enc_min},${camera_fps},${cpu_avg},${cpu_max},${rss_avg},${rss_max},${br_avg},${br_p95},${br_max},${elapsed_s},${temp_start},${temp_end},${throttled_start},${throttled_end},${err_flag},${err_detail_csv}" >>"$CSV"
  rm -f "$sink_file"
  echo "done ${tag}: bitrate_avg=${br_avg} p95=${br_p95} max=${br_max} enc_fps_avg=${enc_avg} errors=${err_flag}"
  [[ "$err_flag" == "yes" ]] && return 1
  return 0
}

run_one() {
  local profile="$1" res="$2"
  parse_res "$res"
  local w="$PARSE_W" h="$PARSE_H" fps="$PARSE_FPS"
  local skip_reason=""

  if [[ "$profile" == "raw-lowres" && ( "$w" -gt 640 || "$h" -gt 480 ) ]]; then
    skip_reason="raw-lowres only for <=640x480"
  fi
  case "$profile" in
    h264-passthrough)
      camera_supports H264 || skip_reason="camera has no H264"
      if [[ -z "$skip_reason" ]]; then
        have_elem h264parse && have_elem mpegtsmux || skip_reason="missing h264parse/mpegtsmux"
      fi
      ;;
    mjpeg-hw)
      camera_supports MJPG || skip_reason="camera has no MJPEG"
      if [[ -z "$skip_reason" ]]; then
        have_elem v4l2jpegdec && have_elem v4l2h264enc || skip_reason="missing v4l2jpegdec/v4l2h264enc"
      fi
      ;;
    mjpeg-sw)
      camera_supports MJPG || skip_reason="camera has no MJPEG"
      if [[ -z "$skip_reason" ]]; then
        have_elem jpegdec && have_elem v4l2convert && have_elem v4l2h264enc || skip_reason="missing jpegdec/v4l2convert/v4l2h264enc"
      fi
      ;;
    raw-lowres)
      camera_supports YUYV || skip_reason="camera has no YUYV"
      if [[ -z "$skip_reason" ]]; then
        have_elem v4l2h264enc || skip_reason="missing v4l2h264enc"
      fi
      ;;
  esac

  if [[ -n "$skip_reason" ]]; then
    echo "SKIP ${profile} ${res}: ${skip_reason}"
    echo "${profile},${w}x${h},${fps},-,yes,\"${skip_reason}\",,,,,,,,,,,,,,,,,," >>"$CSV"
    return 0
  fi

  local bitrate
  bitrate="$(default_bitrate_for_res "$w")"
  local fps_log="${OUT}/logs/${profile}_${w}x${h}@${fps}.camera_fps"
  local camera_fps
  camera_fps="$(probe_camera_fps "$profile" "$w" "$h" "$fps" "$fps_log" || echo n/a)"

  if [[ "$profile" == "mjpeg-hw" ]]; then
    run_runner_bench "$w" "$h" "$fps" "$bitrate" "$camera_fps" || true
  else
    run_gst_bench "$profile" "$w" "$h" "$fps" "default" "$bitrate" "$camera_fps" || true
  fi
}

for profile in "${PROFILES[@]}"; do
  [[ -n "$ONLY_PROFILE" && "$profile" != "$ONLY_PROFILE" ]] && continue
  for res in "${RESOLUTIONS[@]}"; do
    [[ -n "$ONLY_RES" && "$res" != "$ONLY_RES" ]] && continue
    run_one "$profile" "$res"
  done
done

echo "==> results: ${CSV}"
echo "${OUT}"
if [[ "$BENCH_HAD_ERROR" -ne 0 ]]; then
  echo "pipeline-bench: one or more ERROR rows" >&2
  exit 1
fi
exit 0
