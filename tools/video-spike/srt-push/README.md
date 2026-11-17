# srt-push (Phase 0 spike)

Standalone Go program: MPEG-TS on stdin → SRT caller (`github.com/datarhei/gosrt`) → MediaMTX.

**Not part of the agent module.** Own `go.mod`. Do not import from production packages.

## Build (cross-compile for Pi arm64)

```bash
cd tools/video-spike/srt-push
go mod tidy
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o srt-push-linux-arm64 .
```

Also builds for the Mac host:

```bash
CGO_ENABLED=0 go build -o srt-push .
```

gosrt is pure Go (`CGO_ENABLED=0`). This spike pins **v0.11.0** (Go 1.25). Newer gosrt releases need Go ≥ 1.26.

### Stats JSON (stdout, 1 Hz)

`Stats()` must be called on a **reused** `srt.Statistics` value so `interval_*` fields are true per-interval deltas (gosrt diffs against the previous snapshot stored in that struct).

| Field | Notes |
|---|---|
| `interval_byte_sent`, `interval_pkt_retrans`, `interval_mbps_send_rate` | Per-interval (after reuse fix) |
| `mbps_link_capacity` | Present but **unreliable** on a sender/caller (often thousands of Mbps) |
| `byte_avail_send_buf` | Always 0 in gosrt v0.11 (library hardcodes “unlimited”) |
| `mbps_sent_rate`, `ms_rtt`, `byte_send_buf` | Prefer these for controller inputs |

## MediaMTX (Mac)

```bash
export MTX_WEBRTCADDITIONALHOSTS="$(ipconfig getifaddr en0)"
docker compose -f docker-compose.mediamtx-dev.yaml up
```

## Smoke test

On the Pi (after best D3 profile is known):

```bash
# example: replace pipeline with the winning D3 pipeline ending in fdsink fd=1
gst-launch-1.0 ... ! fdsink fd=1 \
  | ./srt-push-linux-arm64 --addr <MAC_LAN_IP>:8890 --streamid publish:dm/test/cam0 --latency 120
```

Browser on the LAN: `http://<MAC_LAN_IP>:8889/dm/test/cam0`
