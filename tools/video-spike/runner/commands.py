"""Parse stdin JSON control commands for the video pipeline runner.

No GStreamer / gi imports — unit-testable with stdlib only.
"""

from __future__ import annotations

import json
from dataclasses import dataclass
from typing import Any, Optional, Union


class CommandError(ValueError):
    """Invalid control command."""


@dataclass(frozen=True)
class SetBitrate:
    bps: int


@dataclass(frozen=True)
class ForceIdr:
    pass


@dataclass(frozen=True)
class Stop:
    pass


Command = Union[SetBitrate, ForceIdr, Stop]


def parse_command(line: str) -> Optional[Command]:
    """Parse one stdin line into a Command.

    Blank lines and whitespace-only lines return None (ignored).
    Raises CommandError on malformed JSON or unknown/invalid commands.
    """
    text = line.strip()
    if not text:
        return None
    try:
        obj: Any = json.loads(text)
    except json.JSONDecodeError as exc:
        raise CommandError(f"invalid JSON: {exc}") from exc
    if not isinstance(obj, dict):
        raise CommandError("command must be a JSON object")
    cmd = obj.get("cmd")
    if cmd == "set_bitrate":
        bps = obj.get("bps")
        if not isinstance(bps, int) or isinstance(bps, bool) or bps <= 0:
            raise CommandError("set_bitrate requires positive int bps")
        return SetBitrate(bps=bps)
    if cmd == "force_idr":
        return ForceIdr()
    if cmd == "stop":
        return Stop()
    raise CommandError(f"unknown cmd: {cmd!r}")
