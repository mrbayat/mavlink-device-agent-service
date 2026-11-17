#!/usr/bin/env bash
# Phase 0 — force_idr via runner with large GOP so natural IDRs cannot mask the result.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/pipelines.sh disable=SC1091
source "${SCRIPT_DIR}/lib/pipelines.sh"

OUT_ROOT="${OUT_ROOT:-${SCRIPT_DIR}/out}"
CAMERA_DEV="${CAMERA_DEV:-/dev/video0}"
WIDTH=1280
HEIGHT=720
FPS=30
# Large GOP: natural IDRs ~ every 600/20.6 ≈ 29 s — must not appear in a 15 s test.
GOP=600
BITRATE=2500000
DURATION=15
IDR_EVERY=3
IDR_METHOD=control
CHECK_ONLY=0
RUNNER="${RUNNER:-$(video_runner_path)}"
CMD_FIFO=""
RUN_PID=""
WATCH_PID=""

usage() {
  cat <<'EOF'
Usage: idr-test.sh [options]

  --check              Report missing tools and exit.
  --camera DEV         USB camera (default /dev/video0)
  --runner PATH        video-pipeline-runner.py
  --idr-method MODE    event|control|auto (default control; event produces no IDR on Pi)
  --gop N              h264_i_frame_period (default 600 — natural IDRs must not mask)
  --out DIR            Output root

Runs the runner 15 s with a large GOP, sends force_idr every 3 s, polls MPEG-TS
for H.264 IDR (NAL type 5). Pass = IDR within ≤ 2 frame intervals after each
command, and spontaneous IDRs (no preceding command) ≈ 0.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --camera) CAMERA_DEV="$2"; shift 2 ;;
    --runner) RUNNER="$2"; shift 2 ;;
    --idr-method) IDR_METHOD="$2"; shift 2 ;;
    --gop) GOP="$2"; shift 2 ;;
    --out) OUT_ROOT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

REQUIRED_PKGS=(python3-gi gir1.2-gstreamer-1.0 gir1.2-gst-plugins-base-1.0)
MISSING=()
command -v python3 >/dev/null 2>&1 || MISSING+=("python3")
if ! python3 -c "import gi; gi.require_version('Gst','1.0'); from gi.repository import Gst" 2>/dev/null; then
  MISSING+=("python3-gi/Gst")
fi
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "missing: ${MISSING[*]}"
  echo "suggested apt: ${REQUIRED_PKGS[*]}"
  [[ "$CHECK_ONLY" -eq 1 ]] && exit 1
  exit 1
fi
[[ "$CHECK_ONLY" -eq 1 ]] && { echo "ok"; exit 0; }
[[ -f "$RUNNER" ]] || { echo "runner not found: ${RUNNER}" >&2; exit 1; }

cleanup() {
  if [[ -n "${RUN_PID}" ]]; then
    if [[ -n "${CMD_FIFO}" && -p "${CMD_FIFO}" ]]; then
      printf '{"cmd":"stop"}\n' >"${CMD_FIFO}" 2>/dev/null || true
    fi
    gst_stop_pid "$RUN_PID" 5
    RUN_PID=""
  fi
  if [[ -n "${WATCH_PID}" ]]; then
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
    WATCH_PID=""
  fi
  spike_cleanup_children
  [[ -n "${CMD_FIFO}" ]] && rm -f "${CMD_FIFO}"
  [[ -n "${TS_FILE:-}" ]] && rm -f "${TS_FILE}.done"
}
trap cleanup EXIT INT TERM

TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT_ROOT}/idr-test-${TS}"
mkdir -p "$OUT" /dev/shm
REPORT="${OUT}/report.txt"
EVENTS="${OUT}/runner.stderr.jsonl"
TS_FILE="${OUT}/stream.ts"
IDR_LOG="${OUT}/idr_seen.jsonl"
CMD_LOG="${OUT}/force_idr_times.txt"
CMD_FIFO="/dev/shm/mavlink-idr-cmd-${TS}.fifo"
rm -f "$CMD_FIFO" "$TS_FILE" "${TS_FILE}.done"
mkfifo "$CMD_FIFO"
: >"$CMD_LOG"
: >"$IDR_LOG"
# Pre-create TS file so the watcher is attached before the first byte (avoids SoS race).
: >"$TS_FILE"

{
  echo "=== idr-test ==="
  echo "runner=${RUNNER} camera=${CAMERA_DEV}"
  echo "gop=${GOP} idr_method=${IDR_METHOD}"
  echo "force_idr every ${IDR_EVERY}s for ${DURATION}s"
  echo "pass: IDR within ≤2 frame intervals after each cmd; spontaneous_idrs≈0"
} | tee "$REPORT"

python3 - "$TS_FILE" "$IDR_LOG" <<'PY' &
import os, sys, time
path, log_path = sys.argv[1], sys.argv[2]
payload = bytearray()
file_pos = 0
scan_at = 0
seen = 0
# Attach immediately to the pre-created file; never skip early bytes.
while not os.path.exists(path):
    time.sleep(0.01)
while True:
    try:
        st = os.stat(path)
    except FileNotFoundError:
        time.sleep(0.01)
        continue
    # Truncate/reuse of the same path (shell redirect) resets the file — resync.
    if st.st_size < file_pos:
        file_pos = 0
        scan_at = 0
        payload = bytearray()
    if st.st_size > file_pos:
        with open(path, "rb") as f:
            f.seek(file_pos)
            chunk = f.read()
        file_pos += len(chunk)
        i = 0
        while i + 188 <= len(chunk):
            if chunk[i] != 0x47:
                i += 1
                continue
            pkt = chunk[i : i + 188]
            i += 188
            # skip adapt+payload only when payload present
            pid = ((pkt[1] & 0x1F) << 8) | pkt[2]
            if pid == 0x1FFF:
                continue
            afc = (pkt[3] >> 4) & 3
            off = 4
            if afc in (2, 3):
                afl = pkt[4]
                off = 5 + afl
            if afc in (1, 3) and off < 188:
                # Strip PES header if present (0x000001 + stream_id) so NAL start
                # codes at the beginning of a PES are not missed after the header.
                pl = bytes(pkt[off:])
                payload.extend(pl)
        j = scan_at
        n = len(payload)
        while j + 4 < n:
            if payload[j] == 0 and payload[j + 1] == 0:
                sc = None
                if payload[j + 2] == 1:
                    sc = 3
                elif j + 3 < n and payload[j + 2] == 0 and payload[j + 3] == 1:
                    sc = 4
                if sc is not None and j + sc < n:
                    nal_hdr = payload[j + sc]
                    # Skip PES stream_id bytes mistaken as NALs (stream_id >= 0xE0 etc.)
                    # H.264 NAL forbidden_zero_bit must be 0.
                    if (nal_hdr & 0x80) == 0:
                        nal = nal_hdr & 0x1F
                        if nal == 5:
                            seen += 1
                            with open(log_path, "a") as lf:
                                lf.write(
                                    f'{{"t":{time.time():.6f},"idr_index":{seen}}}\n'
                                )
                    j += sc + 1
                    continue
            j += 1
        # Keep a larger overlap so start codes split across reads are not lost.
        scan_at = max(0, n - 64)
    else:
        if os.path.exists(path + ".done"):
            break
        time.sleep(0.005)
PY
WATCH_PID=$!
spike_track_pid "$WATCH_PID"

set +e
python3 "$RUNNER" \
  --camera "$CAMERA_DEV" \
  --width "$WIDTH" \
  --height "$HEIGHT" \
  --fps "$FPS" \
  --bitrate "$BITRATE" \
  --gop "$GOP" \
  --idr-method "$IDR_METHOD" \
  <"$CMD_FIFO" >"$TS_FILE" 2>"$EVENTS" &
RUN_PID=$!
set -e
spike_track_pid "$RUN_PID"
exec 3>"$CMD_FIFO"

started=0
for _ in $(seq 1 20); do
  if grep -q '"event":"started"' "$EVENTS" 2>/dev/null; then
    started=1
    break
  fi
  kill -0 "$RUN_PID" 2>/dev/null || break
  sleep 0.5
done
if [[ "$started" -ne 1 ]]; then
  echo "runner failed to start; see ${EVENTS}" | tee -a "$REPORT"
  touch "${TS_FILE}.done"
  exit 1
fi

# Wait for stream-open IDR (first keyframe) so the detector is known live before cmds.
stream_open_idr=no
for _ in $(seq 1 100); do
  if [[ "$(wc -l <"$IDR_LOG" | tr -d ' ')" -ge 1 ]]; then
    stream_open_idr=yes
    break
  fi
  kill -0 "$RUN_PID" 2>/dev/null || break
  sleep 0.05
done
echo "stream_open_idr_seen=${stream_open_idr} (idr_log_lines=$(wc -l <"$IDR_LOG" | tr -d ' '))" | tee -a "$REPORT"
if [[ "$stream_open_idr" != "yes" ]]; then
  echo "WARN: no stream-open IDR detected within 5s — NAL detector may be blind" | tee -a "$REPORT"
fi

# Warm up 2 s so the first natural IDR (frame 0) is behind us before commands.
sleep 2

frame_interval="$(python3 -c 'print(1/20.6)')"
# Poll window = 2 frame intervals + small mux slack
poll_iters="$(python3 -c "import math; print(max(8, int(math.ceil((2*${frame_interval}+0.05)/0.01))))")"

t=0
next_idr=$IDR_EVERY
while [[ $t -lt $DURATION ]]; do
  sleep 1
  t=$((t + 1))
  kill -0 "$RUN_PID" 2>/dev/null || break
  if [[ $t -eq $next_idr && $t -lt $DURATION ]]; then
    now="$(python3 -c 'import time; print(f"{time.time():.6f}")')"
    echo "${now}" >>"$CMD_LOG"
    before="$(wc -l <"$IDR_LOG" | tr -d ' ')"
    printf '{"cmd":"force_idr"}\n' >&3
    echo "==> t=${t}s force_idr wall=${now} idr_seen_before=${before}" | tee -a "$REPORT"
    found=""
    for _ in $(seq 1 "$poll_iters"); do
      sleep 0.01
      after="$(wc -l <"$IDR_LOG" | tr -d ' ')"
      if [[ "$after" -gt "$before" ]]; then
        idr_t="$(tail -n1 "$IDR_LOG" | python3 -c 'import sys,json; print(json.loads(sys.stdin.read())["t"])')"
        found="$idr_t"
        break
      fi
    done
    if [[ -n "$found" ]]; then
      delay="$(python3 -c "print(f'{float('$found')-float('$now'):.6f}')")"
      echo "cmd_wall=${now} idr_wall=${found} delay_s=${delay}" | tee -a "$REPORT"
    else
      echo "cmd_wall=${now} idr_wall=NONE delay_s=timeout" | tee -a "$REPORT"
    fi
    next_idr=$((next_idr + IDR_EVERY))
  fi
done

printf '{"cmd":"stop"}\n' >&3
sleep 1
gst_stop_pid "$RUN_PID" 5
RUN_PID=""
exec 3>&-
touch "${TS_FILE}.done"
sleep 0.2
kill "$WATCH_PID" 2>/dev/null || true
wait "$WATCH_PID" 2>/dev/null || true
rm -f "${TS_FILE}.done"

python3 - "$REPORT" "$CMD_LOG" "$IDR_LOG" "$EVENTS" "$frame_interval" <<'PY'
import json, sys, re
report, cmd_path, idr_path, events_path, fi = sys.argv[1:]
frame_interval = float(fi)
limit = 2 * frame_interval

cmds = [float(ln.strip()) for ln in open(cmd_path) if ln.strip()]
idrs = []
for line in open(idr_path, errors="replace"):
    line = line.strip()
    if not line:
        continue
    idrs.append(json.loads(line)["t"])

# Match each command to the next IDR; count spontaneous IDRs (no preceding unmatched cmd)
matched_delays = []
timeouts = 0
matched_idr_idx = set()
for cmd_t in cmds:
    hit = None
    for i, idr_t in enumerate(idrs):
        if i in matched_idr_idx:
            continue
        if idr_t + 1e-4 >= cmd_t:
            hit = (i, idr_t - cmd_t)
            break
    if hit is None or hit[1] > limit + 0.02:
        # also accept from report timeout lines
        timeouts += 1
        matched_delays.append(None)
    else:
        matched_idr_idx.add(hit[0])
        matched_delays.append(hit[1])

spontaneous = [idrs[i] for i in range(len(idrs)) if i not in matched_idr_idx]
# First IDR at stream start (GOP open) may appear before any command — exclude IDRs
# before the first command if cmds exist.
if cmds:
    spontaneous = [t for t in spontaneous if t >= cmds[0] - 0.05]
else:
    spontaneous = list(idrs)

idr_forced = []
idr_method_selected = []
for line in open(events_path, errors="replace"):
    try:
        o = json.loads(line)
    except json.JSONDecodeError:
        continue
    if o.get("event") == "idr_forced":
        idr_forced.append(o)
    if o.get("event") == "idr_method_selected":
        idr_method_selected.append(o)

valid = [d for d in matched_delays if d is not None]
ok_delays = len(valid) == len(cmds) and all(d <= limit for d in valid) and timeouts == 0
ok_spont = len(spontaneous) == 0
ok_events = len(idr_forced) >= len(cmds)
ok = ok_delays and ok_spont and ok_events

lines = [
    "",
    "=== summary ===",
    f"gop_note=h264_i_frame_period large so natural IDRs cannot mask force_idr",
    f"force_idr_commands={len(cmds)}",
    f"runner_idr_forced_events={len(idr_forced)}",
    f"idr_forced_details={json.dumps(idr_forced)}",
    f"idr_method_selected={json.dumps(idr_method_selected)}",
    f"measured_delays_s={[None if d is None else round(d, 4) for d in matched_delays]}",
    f"timeouts={timeouts}",
    f"spontaneous_idrs_after_first_cmd={len(spontaneous)} times={spontaneous}",
    f"frame_interval_s={frame_interval:.4f} limit_s={limit:.4f} (≤2 frames)",
]
if valid:
    lines.append(f"delay_avg_s={sum(valid)/len(valid):.4f} delay_max_s={max(valid):.4f}")
lines.append(
    f"overall={'PASS' if ok else 'FAIL'} "
    f"(cmd_idrs_ok={ok_delays} spontaneous_ok={ok_spont} events_ok={ok_events})"
)
# Which method worked (last selected, or from idr_forced)
methods = [o.get("method") for o in idr_method_selected if o.get("method")]
if not methods:
    methods = [o.get("method") for o in idr_forced if o.get("method")]
if methods:
    lines.append(f"working_idr_method={methods[-1]} (all_seen={methods})")
open(report, "a").write("\n".join(lines) + "\n")
print("\n".join(lines))
sys.exit(0 if ok else 1)
PY

echo "==> done: ${OUT}"
echo "${OUT}"
