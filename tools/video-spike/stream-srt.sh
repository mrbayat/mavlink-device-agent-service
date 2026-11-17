#!/usr/bin/env bash
# Phase 0 — video-pipeline-runner stdout (MPEG-TS) → srt-push.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/pipelines.sh disable=SC1091
source "${SCRIPT_DIR}/lib/pipelines.sh"

CAMERA_DEV="${CAMERA_DEV:-/dev/video0}"
PROFILE="mjpeg-hw"
RES=""
BITRATE=""
ADDR=""
STREAMID="publish:dm/test/cam0"
LATENCY=120
GOP=20
SRT_PUSH="${SRT_PUSH:-${SCRIPT_DIR}/srt-push/srt-push-linux-arm64}"
RUNNER="${RUNNER:-$(video_runner_path)}"
OUT_ROOT="${OUT_ROOT:-${SCRIPT_DIR}/out}"
RUN_PID=""
SRT_PID=""
CMD_FIFO=""
TS_FIFO=""

usage() {
  cat <<'EOF'
Usage: stream-srt.sh --res WxH@FPS --bitrate BPS --addr HOST:PORT \
         [--streamid ID] [--latency MS] [--camera DEV] [--gop N] \
         [--srt-push PATH] [--runner PATH] [--out DIR]

Runs video-pipeline-runner.py (VBR production pipeline); stdout → srt-push.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) PROFILE="$2"; shift 2 ;;
    --res) RES="$2"; shift 2 ;;
    --bitrate) BITRATE="$2"; shift 2 ;;
    --addr) ADDR="$2"; shift 2 ;;
    --streamid) STREAMID="$2"; shift 2 ;;
    --latency) LATENCY="$2"; shift 2 ;;
    --camera) CAMERA_DEV="$2"; shift 2 ;;
    --gop) GOP="$2"; shift 2 ;;
    --srt-push) SRT_PUSH="$2"; shift 2 ;;
    --runner) RUNNER="$2"; shift 2 ;;
    --variant) shift 2 ;;
    --out) OUT_ROOT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$RES" || -z "$BITRATE" || -z "$ADDR" ]]; then
  echo "required: --res --bitrate --addr" >&2
  usage >&2
  exit 2
fi
[[ -x "$SRT_PUSH" ]] || { echo "srt-push not executable: ${SRT_PUSH}" >&2; exit 1; }
[[ -f "$RUNNER" ]] || { echo "runner not found: ${RUNNER}" >&2; exit 1; }
if [[ "$PROFILE" != "mjpeg-hw" ]]; then
  echo "stream-srt uses the production runner (mjpeg-hw only); got ${PROFILE}" >&2
  exit 2
fi

cleanup() {
  trap - INT TERM EXIT
  if [[ -n "${CMD_FIFO}" && -p "${CMD_FIFO}" ]]; then
    printf '{"cmd":"stop"}\n' >"${CMD_FIFO}" 2>/dev/null || true
  fi
  gst_stop_pid "${RUN_PID:-}" 5
  [[ -n "${RUN_PID:-}" ]] && spike_untrack_pid "$RUN_PID"
  RUN_PID=""
  if [[ -n "${SRT_PID:-}" ]]; then
    gst_stop_pid "$SRT_PID" 5
    spike_untrack_pid "$SRT_PID"
    SRT_PID=""
  fi
  spike_cleanup_children
  [[ -n "${CMD_FIFO}" ]] && rm -f "${CMD_FIFO}"
  [[ -n "${TS_FIFO}" ]] && rm -f "${TS_FIFO}"
}
trap cleanup INT TERM EXIT

parse_res "$RES"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT_ROOT}/stream-srt-${TS}"
mkdir -p "$OUT" /dev/shm
EVENTS="${OUT}/runner.stderr.jsonl"
SRT_LOG="${OUT}/srt-push.log"
CMD_FIFO="/dev/shm/mavlink-stream-srt-cmd-${TS}.fifo"
TS_FIFO="/dev/shm/mavlink-stream-srt-ts-${TS}.fifo"
rm -f "$CMD_FIFO" "$TS_FIFO"
mkfifo "$CMD_FIFO"
mkfifo "$TS_FIFO"

echo "==> stream-srt runner res=${RES} bitrate=${BITRATE} addr=${ADDR} streamid=${STREAMID}"
echo "==> runner=${RUNNER} srt-push=${SRT_PUSH}"
echo "==> logs: ${EVENTS} ${SRT_LOG}"

set +e
"$SRT_PUSH" --addr "$ADDR" --streamid "$STREAMID" --latency "$LATENCY" \
  <"$TS_FIFO" >"$SRT_LOG" 2>&1 &
SRT_PID=$!
python3 "$RUNNER" \
  --camera "$CAMERA_DEV" \
  --width "$PARSE_W" \
  --height "$PARSE_H" \
  --fps "$PARSE_FPS" \
  --bitrate "$BITRATE" \
  --gop "$GOP" \
  <"$CMD_FIFO" >"$TS_FIFO" 2>"$EVENTS" &
RUN_PID=$!
set -e
spike_track_pid "$SRT_PID"
spike_track_pid "$RUN_PID"
exec 3>"$CMD_FIFO"

started=0
for _ in $(seq 1 30); do
  if grep -q '"event":"started"' "$EVENTS" 2>/dev/null; then
    started=1
    break
  fi
  kill -0 "$RUN_PID" 2>/dev/null || break
  sleep 0.5
done
if [[ "$started" -ne 1 ]]; then
  echo "runner failed to start; see ${EVENTS}" >&2
  exit 1
fi

echo "==> running (Ctrl-C to stop). runner_pid=${RUN_PID} srt_pid=${SRT_PID}"
while kill -0 "$RUN_PID" 2>/dev/null && kill -0 "$SRT_PID" 2>/dev/null; do
  sleep 1
done
cleanup
trap - INT TERM EXIT
echo "==> stopped. logs in ${OUT}"
echo "${OUT}"
