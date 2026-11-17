#!/usr/bin/env python3
"""Phase 0 spike — GStreamer pipeline runner (ARCHITECTURE §5.2).

stdout: MPEG-TS bytes ONLY (fdsink fd=1)
stdin:  JSON commands, one per line (set_bitrate / force_idr / stop)
stderr: JSON events, one per line

Exit codes:
  0  clean stop (stop cmd, SIGINT/SIGTERM, or EOS) — signals emit event=stopping
  1  pipeline / runtime error
  2  usage / argument error
  3  stop timeout (forced kill of main loop)
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import sys
import threading
import time
from typing import Any, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from commands import (  # noqa: E402
    CommandError,
    ForceIdr,
    SetBitrate,
    Stop,
    parse_command,
)

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_USAGE = 2
EXIT_STOP_TIMEOUT = 3

STOP_TIMEOUT_SEC = 5.0
# ~2 frame intervals at 20.6 fps ≈ 97 ms; use 150 ms for auto verify.
AUTO_IDR_WAIT_MS = 150


def emit(event: str, **fields: Any) -> None:
    obj = {"event": event, **fields}
    sys.stderr.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stderr.flush()


def build_extra_controls(bitrate: int, gop: int, force_key_frame: bool = False) -> str:
    parts = [
        f"video_bitrate={bitrate}",
        "video_bitrate_mode=0",
        f"h264_i_frame_period={gop}",
        "repeat_sequence_header=1",
    ]
    if force_key_frame:
        parts.append("force_key_frame=1")
    return "controls," + ",".join(parts)


def buffer_contains_idr(data: bytes) -> bool:
    """True if H.264 byte-stream payload contains an IDR NAL (type 5)."""
    n = len(data)
    i = 0
    while i + 4 < n:
        if data[i] == 0 and data[i + 1] == 0:
            sc = None
            if data[i + 2] == 1:
                sc = 3
            elif data[i + 2] == 0 and data[i + 3] == 1:
                sc = 4
            if sc is not None and i + sc < n:
                if (data[i + sc] & 0x1F) == 5:
                    return True
                i += sc + 1
                continue
        i += 1
    return False


def parse_args(argv: Optional[list[str]] = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="MAVLink video pipeline runner (spike)")
    p.add_argument("--camera", default="/dev/video0")
    p.add_argument("--width", type=int, default=1280)
    p.add_argument("--height", type=int, default=720)
    p.add_argument("--fps", type=int, default=30)
    p.add_argument("--bitrate", type=int, default=2500000)
    p.add_argument("--gop", type=int, default=20, help="h264_i_frame_period")
    p.add_argument(
        "--idr-method",
        choices=("event", "control", "auto"),
        default="control",
        help=(
            "force_idr method (default control). "
            "control=V4L2 force_key_frame via extra-controls (measured ~52 ms on Pi). "
            "event=GstVideo upstream force-key-unit (send_ok but no IDR on GStreamer 1.26.2/Pi). "
            "auto=prefer control, fall back to event only if control fails"
        ),
    )
    return p.parse_args(argv)


def structure_from_controls(ctrl: str) -> Any:
    from gi.repository import Gst

    parsed = Gst.Structure.from_string(ctrl)
    struct = parsed[0] if isinstance(parsed, tuple) else parsed
    if struct is None:
        raise RuntimeError(f"Structure.from_string returned None for {ctrl!r}")
    return struct


def main(argv: Optional[list[str]] = None) -> int:
    try:
        args = parse_args(argv)
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else EXIT_USAGE
        return code if code else EXIT_OK

    if args.bitrate <= 0 or args.width <= 0 or args.height <= 0 or args.fps <= 0 or args.gop <= 0:
        emit("error", msg="invalid numeric args")
        return EXIT_USAGE

    try:
        import gi

        gi.require_version("Gst", "1.0")
        gi.require_version("GstVideo", "1.0")
        from gi.repository import GLib, Gst, GstVideo
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write(
            json.dumps({"event": "error", "msg": f"gi/Gst import failed: {exc}"}) + "\n"
        )
        sys.stderr.flush()
        return EXIT_ERROR

    Gst.init(None)

    bitrate = args.bitrate
    gop = args.gop
    idr_method = args.idr_method
    caps_jpeg = (
        f"image/jpeg,width={args.width},height={args.height},framerate={args.fps}/1"
    )
    h264_caps = "video/x-h264,profile=constrained-baseline,level=(string)4"
    extra = build_extra_controls(bitrate, gop)

    desc = (
        f"v4l2src device={args.camera} ! {caps_jpeg} ! v4l2jpegdec ! "
        f"v4l2h264enc name=enc extra-controls=\"{extra}\" ! {h264_caps} ! "
        f"h264parse name=parse config-interval=-1 ! "
        f"mpegtsmux name=mux alignment=7 ! fdsink fd=1 sync=false"
    )

    try:
        pipeline = Gst.parse_launch(desc)
    except Exception as exc:  # noqa: BLE001
        emit("error", msg=f"parse_launch failed: {exc}")
        return EXIT_ERROR

    enc = pipeline.get_by_name("enc")
    if enc is None:
        emit("error", msg="encoder element 'enc' not found")
        return EXIT_ERROR

    loop = GLib.MainLoop()
    state: dict[str, Any] = {
        "exit_code": EXIT_OK,
        "stopping": False,
        "frame_count": 0,
        "last_fps_t": time.monotonic(),
        "frames_in_window": 0,
        "idr_count": 0,
        "await_idr_baseline": None,
        "auto_pending": False,
        "auto_pending_method": None,
        "idr_method_selected": None,
    }
    state_lock = threading.Lock()

    def request_stop(code: int = EXIT_OK) -> None:
        with state_lock:
            if state["stopping"]:
                return
            state["stopping"] = True
            state["exit_code"] = code
        pipeline.send_event(Gst.Event.new_eos())

        def force_quit() -> bool:
            if loop.is_running():
                emit("error", msg=f"stop timeout after {STOP_TIMEOUT_SEC}s")
                with state_lock:
                    if state["exit_code"] == EXIT_OK:
                        state["exit_code"] = EXIT_STOP_TIMEOUT
                loop.quit()
            return False

        GLib.timeout_add(int(STOP_TIMEOUT_SEC * 1000), force_quit)

        def try_null() -> bool:
            pipeline.set_state(Gst.State.NULL)
            if loop.is_running():
                loop.quit()
            return False

        GLib.timeout_add(2000, try_null)

    def set_bitrate(bps: int) -> None:
        nonlocal bitrate
        bitrate = bps
        ctrl = build_extra_controls(bitrate, gop)
        try:
            enc.set_property("extra-controls", structure_from_controls(ctrl))
            emit("bitrate_set", bps=bps)
        except Exception as exc:  # noqa: BLE001
            emit("error", msg=f"set_bitrate failed: {exc}")

    def _make_upstream_force_key_unit():
        make = getattr(GstVideo, "video_event_new_upstream_force_key_unit", None)
        if make is None:
            make = getattr(GstVideo, "event_new_upstream_force_key_unit", None)
        if make is None:
            return None
        return make(Gst.CLOCK_TIME_NONE, True, 0)

    def force_idr_via_event() -> dict[str, Any]:
        """Send UPSTREAM force-key-unit so v4l2videoenc maps it to force_key_frame.

        GStreamer 1.26 v4l2videoenc consumes this on its src pad. Prefer sending
        from a *downstream* sink (parse.sink) so the event travels upstream into
        the encoder; also try enc.src and parse.src. New event object per attempt.
        """
        if (
            getattr(GstVideo, "video_event_new_upstream_force_key_unit", None) is None
            and getattr(GstVideo, "event_new_upstream_force_key_unit", None) is None
        ):
            return {
                "ok": False,
                "method": "event",
                "send_ok": False,
                "detail": "GstVideo.video_event_new_upstream_force_key_unit missing",
            }

        parse = pipeline.get_by_name("parse")
        candidates: list[tuple[str, Any]] = []
        # Downstream sink first: event walks upstream into enc.src event handler.
        if parse is not None:
            psink = parse.get_static_pad("sink")
            if psink is not None:
                candidates.append(("parse.sink", psink))
        esrc = enc.get_static_pad("src")
        if esrc is not None:
            candidates.append(("enc.src", esrc))
        if parse is not None:
            psrc = parse.get_static_pad("src")
            if psrc is not None:
                candidates.append(("parse.src", psrc))

        attempts: list[str] = []
        for pad_name, pad in candidates:
            ev = _make_upstream_force_key_unit()
            if ev is None:
                break
            send_ok = bool(pad.send_event(ev))
            attempts.append(f"{pad_name}={send_ok}")
            if send_ok:
                return {
                    "ok": True,
                    "method": "event",
                    "send_ok": True,
                    "detail": ";".join(attempts),
                    "pad": pad_name,
                }

        # Last resort: GstForceKeyUnit custom upstream on parse.sink / enc.src
        for pad_name, pad in candidates[:2]:
            structure = Gst.Structure.new_empty("GstForceKeyUnit")
            structure.set_value("all-headers", True)
            ev2 = Gst.Event.new_custom(Gst.EventType.CUSTOM_UPSTREAM, structure)
            send_ok = bool(pad.send_event(ev2))
            attempts.append(f"custom:{pad_name}={send_ok}")
            if send_ok:
                return {
                    "ok": True,
                    "method": "event",
                    "send_ok": True,
                    "detail": ";".join(attempts),
                    "pad": f"custom:{pad_name}",
                }

        return {
            "ok": False,
            "method": "event",
            "send_ok": False,
            "detail": ";".join(attempts) if attempts else "no pads",
        }

    def force_idr_via_control() -> dict[str, Any]:
        """Pulse V4L2 force_key_frame (button, write-only, execute-on-write) in-process."""
        # Prefer the button alone; same extra-controls path that works for bitrate.
        try:
            enc.set_property(
                "extra-controls",
                structure_from_controls("controls,force_key_frame=1"),
            )
            return {
                "ok": True,
                "method": "control",
                "send_ok": True,
                "detail": "extra-controls force_key_frame=1 (button execute-on-write)",
            }
        except Exception as exc1:  # noqa: BLE001
            try:
                ctrl = build_extra_controls(bitrate, gop, force_key_frame=True)
                enc.set_property("extra-controls", structure_from_controls(ctrl))
                return {
                    "ok": True,
                    "method": "control",
                    "send_ok": True,
                    "detail": f"extra-controls full+force_key_frame=1 (after: {exc1})",
                }
            except Exception as exc2:  # noqa: BLE001
                return {
                    "ok": False,
                    "method": "control",
                    "send_ok": False,
                    "detail": f"control failed: {exc1}; full: {exc2}",
                }

    def _finish_auto_if_idr_seen() -> bool:
        """Return True if auto pending and a new IDR was observed."""
        with state_lock:
            if not state["auto_pending"]:
                return False
            baseline = state["await_idr_baseline"]
            if baseline is None:
                return False
            if state["idr_count"] > baseline:
                state["auto_pending"] = False
                state["await_idr_baseline"] = None
                state["idr_method_selected"] = state.get("auto_pending_method") or "control"
                return True
        return False

    def auto_timeout_fallback() -> bool:
        # auto prefers control; this path only runs if control did not produce an IDR.
        if _finish_auto_if_idr_seen():
            emit("idr_method_selected", method="control", reason="idr_observed")
            return False
        with state_lock:
            if not state["auto_pending"]:
                return False
            state["auto_pending"] = False
            state["await_idr_baseline"] = None
        result = force_idr_via_event()
        payload = {
            "method": result["method"],
            "send_ok": result["send_ok"],
            "ok": result["ok"],
            "detail": result["detail"],
            "fallback": True,
        }
        if result.get("pad"):
            payload["pad"] = result["pad"]
        emit("idr_forced", **payload)
        with state_lock:
            state["idr_method_selected"] = "event"
        emit(
            "idr_method_selected",
            method="event",
            reason="control_no_idr_in_window",
        )
        return False

    def force_idr() -> None:
        try:
            if idr_method == "control":
                result = force_idr_via_control()
                emit(
                    "idr_forced",
                    method=result["method"],
                    send_ok=result["send_ok"],
                    ok=result["ok"],
                    detail=result["detail"],
                )
                with state_lock:
                    state["idr_method_selected"] = "control"
                return

            if idr_method == "event":
                result = force_idr_via_event()
                payload = {
                    "method": result["method"],
                    "send_ok": result["send_ok"],
                    "ok": result["ok"],
                    "detail": result["detail"],
                }
                if result.get("pad"):
                    payload["pad"] = result["pad"]
                emit("idr_forced", **payload)
                with state_lock:
                    state["idr_method_selected"] = "event"
                return

            # auto: prefer control (measured working); fall back to event only if no IDR.
            with state_lock:
                state["await_idr_baseline"] = state["idr_count"]
                state["auto_pending"] = True
                state["auto_pending_method"] = "control"
            result = force_idr_via_control()
            emit(
                "idr_forced",
                method=result["method"],
                send_ok=result["send_ok"],
                ok=result["ok"],
                detail=result["detail"],
                auto=True,
            )
            if _finish_auto_if_idr_seen():
                emit(
                    "idr_method_selected",
                    method="control",
                    reason="idr_observed_immediate",
                )
                return
            GLib.timeout_add(AUTO_IDR_WAIT_MS, auto_timeout_fallback)
        except Exception as exc:  # noqa: BLE001
            emit("error", msg=f"force_idr failed: {exc}")
            emit("idr_forced", method=idr_method, send_ok=False, ok=False, detail=str(exc))

    def on_bus_message(_bus: Any, msg: Any) -> None:
        t = msg.type
        if t == Gst.MessageType.ERROR:
            err, debug = msg.parse_error()
            emit("error", msg=str(err), debug=debug or "")
            with state_lock:
                state["exit_code"] = EXIT_ERROR
            request_stop(EXIT_ERROR)
        elif t == Gst.MessageType.EOS:
            emit("eos")
            pipeline.set_state(Gst.State.NULL)
            if loop.is_running():
                loop.quit()
        elif t == Gst.MessageType.WARNING:
            warn, debug = msg.parse_warning()
            # Never emit as "error" — that false-triggers bench.
            emit("warning", msg=str(warn), debug=debug or "")

    bus = pipeline.get_bus()
    bus.add_signal_watch()
    bus.connect("message", on_bus_message)

    def on_enc_buffer(_pad: Any, info: Any) -> Any:
        buf = info.get_buffer()
        with state_lock:
            state["frame_count"] += 1
            state["frames_in_window"] += 1
        if buf is not None:
            try:
                success, mapinfo = buf.map(Gst.MapFlags.READ)
                if success:
                    try:
                        if buffer_contains_idr(bytes(mapinfo.data)):
                            with state_lock:
                                state["idr_count"] += 1
                            if _finish_auto_if_idr_seen():
                                GLib.idle_add(
                                    lambda: (
                                        emit(
                                            "idr_method_selected",
                                            method="event",
                                            reason="idr_observed",
                                        ),
                                        False,
                                    )[1]
                                )
                    finally:
                        buf.unmap(mapinfo)
            except Exception:  # noqa: BLE001
                pass
        return Gst.PadProbeReturn.OK

    src_pad = enc.get_static_pad("src")
    if src_pad is not None:
        src_pad.add_probe(Gst.PadProbeType.BUFFER, on_enc_buffer)

    def fps_tick() -> bool:
        with state_lock:
            if state["stopping"]:
                return False
            n = state["frames_in_window"]
            state["frames_in_window"] = 0
            now = time.monotonic()
            dt = now - state["last_fps_t"]
            state["last_fps_t"] = now
        fps_val = (n / dt) if dt > 0 else 0.0
        emit("fps", value=round(fps_val, 2))
        return True

    GLib.timeout_add_seconds(1, fps_tick)

    def stdin_thread() -> None:
        try:
            for raw in sys.stdin:
                try:
                    cmd = parse_command(raw)
                except CommandError as exc:
                    emit("error", msg=f"bad command: {exc}")
                    continue
                if cmd is None:
                    continue
                if isinstance(cmd, SetBitrate):
                    GLib.idle_add(lambda b=cmd.bps: (set_bitrate(b), False)[1])
                elif isinstance(cmd, ForceIdr):
                    GLib.idle_add(lambda: (force_idr(), False)[1])
                elif isinstance(cmd, Stop):
                    GLib.idle_add(lambda: (request_stop(EXIT_OK), False)[1])
                    return
        except Exception as exc:  # noqa: BLE001
            emit("error", msg=f"stdin reader: {exc}")
            GLib.idle_add(lambda: (request_stop(EXIT_ERROR), False)[1])

    def on_signal(signum: int, _frame: Any) -> None:
        # Normal supervisor stop (SIGINT/SIGTERM) — never an error event.
        emit("stopping", reason="signal", signal=int(signum))
        GLib.idle_add(lambda: (request_stop(EXIT_OK), False)[1])

    signal.signal(signal.SIGINT, on_signal)
    signal.signal(signal.SIGTERM, on_signal)

    ret = pipeline.set_state(Gst.State.PLAYING)
    if ret == Gst.StateChangeReturn.FAILURE:
        emit("error", msg="failed to set PLAYING")
        pipeline.set_state(Gst.State.NULL)
        return EXIT_ERROR

    emit(
        "started",
        camera=args.camera,
        width=args.width,
        height=args.height,
        fps=args.fps,
        bitrate=bitrate,
        gop=gop,
        idr_method=idr_method,
    )

    t = threading.Thread(target=stdin_thread, name="stdin-cmd", daemon=True)
    t.start()

    try:
        loop.run()
    finally:
        pipeline.set_state(Gst.State.NULL)

    with state_lock:
        return int(state["exit_code"])


if __name__ == "__main__":
    sys.exit(main())
