# Agent video — ops (dev + staging)

## Staging install (Pi with working MAVLink agent)

```bash
# From the dist tarball or packaging/ next to the linux/arm64 binary:
sudo ./install-video.sh --check
sudo ./install-video.sh                  # bitrate 1 Mbps, SRT latency 400 ms
sudo ./install-video.sh --bitrate 800000 # if uplink is tight
sudo ./install-video.sh --latency 500    # if srt_rtt_ms is higher
```

Options: `--srt-port 8890`, `--token-port 8443`, `--latency MS`, `--force` (backup + overwrite `video.yaml`), `--uninstall` (video binary/unit only).

Prerequisite: the **DM Link Connection Package** (MAVLink agent) must already be installed (`/etc/mavlink-device-agent/agent.yaml` and the `mavlink-device-agent` unit). The video installer refuses to continue with a clear message if it is missing.

`install-video.sh` reads **`/etc/mavlink-device-agent/agent.yaml`** keys `id`, `router`, `server_name`, `ca_file`, `cert_file`, `key_file` and writes `video.yaml` with:

- `srt.streamid: publish:dm/<id>/cam0`
- `srt.address: <router-host>:8890`
- `srt.latency_ms: 400` (default; override with `--latency`)
- `encoder.bitrate_bps: 1000000`
- `auth.token_url: https://<router-host>:8443/v1/token`
- same client certs as the MAVLink agent

Config ownership: `root:<unit-group> 0640` so the unit user can read it.

### SRT latency rule of thumb

Set `srt.latency_ms` ≈ **2.5–4 × `srt_rtt_ms`**. Over the internet this deployment measured RTT ≈ 150 ms and 1–4 % uplink loss; `120` was too short for retransmits and the picture broke, **`400` was clean**. Higher latency adds that much picture delay.

Binary: **`/usr/local/bin/mavlink-device-agent-video`** (does not replace `/usr/bin/mavlink-device-agent`).

Unit limits: `Nice=10`, `CPUQuota=150%`, `MemoryMax=256M`, `IOSchedulingClass=idle`.

Removal: `sudo ./install-video.sh --uninstall` then optionally delete `video.yaml`. MAVLink service stays running.

## Status line

Every `status_interval` (10 s): state, fps, app bytes/s, `srt_connected`, `srt_rtt_ms`, interval loss/retrans, `srt_send_buf`, reconnects, `auth=`, `token_errors`.

## Recognising an uplink that cannot carry the bitrate

| Symptom | Meaning | Action |
|---|---|---|
| `srt_rtt_ms` keeps rising (seconds) | Send queue building on a slow link | Lower `encoder.bitrate_bps`, restart unit |
| `srt_interval_loss` ≈ packets sent in the interval | Almost everything needs ARQ / is dropped | Lower bitrate; check LTE/Wi-Fi |
| `srt_send_buf` stuck in hundreds of KB | >1 s of video buffered in SRT | Lower bitrate; Phase 5 controller will automate this |
| Grey / broken picture with moderate loss | `latency_ms` too low for RTT | Raise `--latency` (see rule of thumb) |

```bash
sudo systemctl restart mavlink-device-agent-video
sudo journalctl -u mavlink-device-agent-video -f
```

## Dev (Mac / open stack)

See Phase 2 / 6b docs: `auth.mode: none` only against the open MediaMTX stack; staging and production use `auth.mode: token`.
