#!/usr/bin/env python3
"""Fake pipeline runner for supervisor integration tests (no GStreamer)."""
from __future__ import annotations

import json
import os
import signal
import sys
import threading
import time

CMD_LOG = os.environ.get("FAKE_RUNNER_CMD_LOG", "")
MODE = os.environ.get("FAKE_RUNNER_MODE", "stream")  # stream|stall|exit_soon|slow_start
DURATION = float(os.environ.get("FAKE_RUNNER_DURATION", "30"))
STARTUP_DELAY = float(os.environ.get("FAKE_RUNNER_STARTUP_DELAY", "0"))
PLAIN_STDERR = os.environ.get("FAKE_RUNNER_PLAIN_STDERR", "")


def emit(event: str, **fields):
    sys.stderr.write(json.dumps({"event": event, **fields}, separators=(",", ":")) + "\n")
    sys.stderr.flush()


def log_cmd(obj):
    if not CMD_LOG:
        return
    with open(CMD_LOG, "a", encoding="utf-8") as f:
        f.write(json.dumps(obj) + "\n")


stop = threading.Event()


def on_signal(signum, _frame):
    emit("stopping", reason="signal", signal=signum)
    stop.set()


signal.signal(signal.SIGINT, on_signal)
signal.signal(signal.SIGTERM, on_signal)


def stdin_loop():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            emit("error", msg="bad command")
            continue
        log_cmd(obj)
        cmd = obj.get("cmd")
        if cmd == "stop":
            stop.set()
            return
        if cmd == "force_idr":
            emit("idr_forced", method="control", ok=True)
        if cmd == "set_bitrate":
            emit("bitrate_set", bps=obj.get("bps"))


def main() -> int:
    emit("started", camera="/dev/fake", width=1280, height=720, fps=20, bitrate=2500000, gop=20, idr_method="control")
    if PLAIN_STDERR:
        for _ in range(3):
            sys.stderr.write(PLAIN_STDERR + "\n")
            sys.stderr.flush()
    t = threading.Thread(target=stdin_loop, daemon=True)
    t.start()

    if MODE == "exit_soon":
        time.sleep(0.2)
        emit("error", msg="synthetic crash")
        return 1

    if MODE == "slow_start" and STARTUP_DELAY > 0:
        time.sleep(STARTUP_DELAY)

    pkt = bytes([0x47] + [0] * 187)
    deadline = time.time() + DURATION
    while not stop.is_set() and time.time() < deadline:
        if MODE == "stall":
            time.sleep(0.2)
            continue
        try:
            sys.stdout.buffer.write(pkt * 7)
            sys.stdout.buffer.flush()
        except BrokenPipeError:
            return 0
        emit("fps", value=20.0)
        time.sleep(0.05)
    emit("eos")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
