#!/usr/bin/env bash
# Phase 0 D4 — in-process bitrate changes via video-pipeline-runner (ARCHITECTURE §5.4).
# v4l2-ctl on /dev/video11 does NOT work (bcm2835-codec mem2mem: controls are per fd).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/pipelines.sh disable=SC1091
source "${SCRIPT_DIR}/lib/pipelines.sh"

OUT_ROOT="${OUT_ROOT:-${SCRIPT_DIR}/out}"
CAMERA_DEV="${CAMERA_DEV:-/dev/video0}"
WIDTH=1280
HEIGHT=720
FPS=30
GOP=20
PHASE_SEC=10
CHECK_ONLY=0
RUNNER="${RUNNER:-$(video_runner_path)}"
PHASES_BPS=(2500000 1000000 4000000 500000)
CMD_FIFO=""
RUN_PID=""

usage() {
  cat <<'EOF'
Usage: bitrate-change-test.sh [options]

  --check           Report missing tools and exit.
  --camera DEV      USB camera (default /dev/video0)
  --runner PATH     video-pipeline-runner.py path
  --out DIR         Output root (default ./out)

Drives the runner via stdin set_bitrate (2.5→1.0→4.0→0.5 Mbps, 10 s each).
Measures per-second stdout MPEG-TS bytes; reports mean/max, ratio, settle time.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --camera) CAMERA_DEV="$2"; shift 2 ;;
    --runner) RUNNER="$2"; shift 2 ;;
    --out) OUT_ROOT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

REQUIRED_CMDS=(python3)
REQUIRED_PKGS=(python3-gi gir1.2-gstreamer-1.0 gir1.2-gst-plugins-base-1.0)
MISSING=()
for cmd in "${REQUIRED_CMDS[@]}"; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
if ! python3 -c "import gi; gi.require_version('Gst','1.0'); from gi.repository import Gst" 2>/dev/null; then
  MISSING+=("python3-gi/Gst")
fi
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "missing: ${MISSING[*]}"
  echo "suggested apt: ${REQUIRED_PKGS[*]} gstreamer1.0-plugins-good gstreamer1.0-plugins-bad"
  [[ "$CHECK_ONLY" -eq 1 ]] && exit 1
  exit 1
fi
[[ "$CHECK_ONLY" -eq 1 ]] && { echo "ok"; exit 0; }

if [[ ! -f "$RUNNER" ]]; then
  echo "runner not found: ${RUNNER}" >&2
  exit 1
fi

cleanup() {
  if [[ -n "${RUN_PID}" ]]; then
    if [[ -n "${CMD_FIFO}" && -p "${CMD_FIFO}" ]]; then
      printf '{"cmd":"stop"}\n' >"${CMD_FIFO}" 2>/dev/null || true
    fi
    gst_stop_pid "$RUN_PID" 5
    spike_untrack_pid "$RUN_PID"
    RUN_PID=""
  fi
  spike_cleanup_children
  [[ -n "${CMD_FIFO}" ]] && rm -f "${CMD_FIFO}"
  [[ -n "${TS_FILE:-}" ]] && rm -f "${TS_FILE}"
}
trap cleanup EXIT INT TERM

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT_ROOT}/bitrate-change-${TS}"
mkdir -p "$OUT" /dev/shm
REPORT="${OUT}/report.txt"
SERIES="${OUT}/bitrate_per_sec.csv"
EVENTS="${OUT}/runner.stderr.jsonl"
TS_FILE="/dev/shm/mavlink-bitrate-change-${TS}.ts"
CMD_FIFO="/dev/shm/mavlink-bitrate-cmd-${TS}.fifo"
rm -f "$TS_FILE" "$CMD_FIFO"
mkfifo "$CMD_FIFO"
echo "t_sec,file_bytes,delta_bytes,bits_per_sec,requested_bps,phase" >"$SERIES"

{
  echo "=== bitrate-change-test (runner / in-process extra-controls) ==="
  echo "NOTE: v4l2-ctl -c video_bitrate=… on /dev/video11 has NO effect on a running"
  echo "pipeline. bcm2835-codec is mem2mem; V4L2 controls are per file handle."
  echo "Only setting v4l2h264enc extra-controls inside the owning process works."
  echo "runner=${RUNNER}"
  echo "camera=${CAMERA_DEV} ${WIDTH}x${HEIGHT}@${FPS} gop=${GOP}"
  echo "phases_bps=${PHASES_BPS[*]} phase_sec=${PHASE_SEC}"
} | tee "$REPORT"

BITRATE0="${PHASES_BPS[0]}"
set +e
python3 "$RUNNER" \
  --camera "$CAMERA_DEV" \
  --width "$WIDTH" \
  --height "$HEIGHT" \
  --fps "$FPS" \
  --bitrate "$BITRATE0" \
  --gop "$GOP" \
  <"$CMD_FIFO" >"$TS_FILE" 2>"$EVENTS" &
RUN_PID=$!
set -e
spike_track_pid "$RUN_PID"

# Keep fifo writer open so the runner's stdin does not see EOF.
exec 3>"$CMD_FIFO"

started=0
for _ in $(seq 1 20); do
  if grep -q '"event":"started"' "$EVENTS" 2>/dev/null; then
    started=1
    break
  fi
  if ! kill -0 "$RUN_PID" 2>/dev/null; then
    break
  fi
  sleep 0.5
done
if [[ "$started" -ne 1 ]]; then
  echo "runner failed to start; see ${EVENTS}" | tee -a "$REPORT"
  exit 1
fi
echo "==> runner started pid=${RUN_PID}" | tee -a "$REPORT"

send_cmd() {
  printf '%s\n' "$1" >&3
}

REQUESTED=$BITRATE0
t=0
prev_bytes=0
phase_idx=0

for want in "${PHASES_BPS[@]}"; do
  phase_idx=$((phase_idx + 1))
  phase_name="phase${phase_idx}_${want}"
  if [[ "$want" != "$REQUESTED" ]]; then
    echo "==> t=${t}s set_bitrate ${want}" | tee -a "$REPORT"
    send_cmd "{\"cmd\":\"set_bitrate\",\"bps\":${want}}"
    REQUESTED=$want
  fi
  local_i=0
  while [[ $local_i -lt $PHASE_SEC ]]; do
    sleep 1
    t=$((t + 1))
    local_i=$((local_i + 1))
    if ! kill -0 "$RUN_PID" 2>/dev/null; then
      echo "runner died at t=${t}" | tee -a "$REPORT"
      break 2
    fi
    bytes=0
    [[ -f "$TS_FILE" ]] && bytes=$(wc -c <"$TS_FILE" | tr -d ' ')
    delta=$((bytes - prev_bytes))
    bps=$((delta * 8))
    echo "${t},${bytes},${delta},${bps},${REQUESTED},${phase_name}" >>"$SERIES"
    prev_bytes=$bytes
  done
done

send_cmd '{"cmd":"stop"}'
# Give runner a moment to EOS; cleanup trap finishes stop.
sleep 1
gst_stop_pid "$RUN_PID" 5
RUN_PID=""
exec 3>&-

python3 - "$SERIES" "$REPORT" "$EVENTS" <<'PY'
import csv, json, sys
series, report, events_path = sys.argv[1], sys.argv[2], sys.argv[3]
rows = list(csv.DictReader(open(series)))
phases = {}
phase_order = []
for r in rows:
    p = r["phase"]
    if p not in phases:
        phase_order.append(p)
    phases.setdefault(p, []).append(float(r["bits_per_sec"]))

def settle(rows, change_t, target, window=3, tol=0.35, max_look=10):
    lo, hi = target * (1 - tol), target * (1 + tol)
    for end in range(change_t + window, change_t + max_look + 1):
        xs = [float(r["bits_per_sec"]) for r in rows if end - window + 1 <= int(r["t_sec"]) <= end]
        if not xs:
            continue
        m = sum(xs) / len(xs)
        # VBR ≈ 65–70% of target (ceiling)
        if lo * 0.55 <= m <= hi:
            return end - change_t, m
    return None, None

lines = ["", "=== per-phase mean/max and actual/target ==="]
for p in phase_order:
    xs = phases[p]
    mean = sum(xs) / len(xs) if xs else 0.0
    mx = max(xs) if xs else 0.0
    target = int(p.rsplit("_", 1)[-1])
    ratio = (mean / target) if target else 0.0
    lines.append(
        f"{p}: mean_bps={mean:.0f} max_bps={mx:.0f} target={target} ratio_actual_target={ratio:.3f}"
    )

for i, tgt in enumerate([1000000, 4000000, 500000]):
    change_t = 10 * (i + 1)
    st, sm = settle(rows, change_t, tgt)
    lines.append("")
    lines.append(f"=== change→{tgt} at t={change_t}s ===")
    if st is not None:
        lines.append(f"settle_time_s={st} settled_mean_bps={sm:.0f}")
    else:
        lines.append("settle_time_s=not_reached_within_10s")

bitrate_set_n = 0
try:
    for line in open(events_path, errors="replace"):
        try:
            o = json.loads(line)
        except json.JSONDecodeError:
            continue
        if o.get("event") == "bitrate_set":
            bitrate_set_n += 1
except OSError:
    pass
lines.append("")
lines.append(f"runner_bitrate_set_events={bitrate_set_n}")
lines.append("VBR note: actual output typically 65–70% of target; target acts as ceiling.")
open(report, "a").write("\n".join(lines) + "\n")
print("\n".join(lines))
PY

echo "==> done: ${OUT}"
echo "${OUT}"
