# OPS — install `agent video` on a Pi (dev / Phase 2)

Does **not** modify `nfpm.yaml` or `install.sh` (Phase 10). Manual steps only.

## Prerequisites

- Phase 1 Video Service running on the Mac (`make up` in `mavlink-device-video-service`).
- Pi packages: `python3-gi`, GStreamer plugins (same set as Phase 0 `camera-probe.sh --check`), `v4l-utils`.
- USB camera attached.

## Build (from macOS)

```bash
cd mavlink-device-agent-service
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o mavlink-device-agent ./cmd/agent
scp mavlink-device-agent pi@<pi>:/tmp/
```

## Install on Pi

```bash
sudo install -m 0755 /tmp/mavlink-device-agent /usr/bin/mavlink-device-agent
sudo mkdir -p /etc/mavlink-device-agent
sudo cp packaging/video.yaml.example /etc/mavlink-device-agent/video.yaml
# Edit srt.address to the Mac LAN IP:8890 and streamid publish:dm/<id>/cam0
sudo nano /etc/mavlink-device-agent/video.yaml

sudo cp packaging/mavlink-device-agent-video.service /lib/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now mavlink-device-agent-video
```

## Check

```bash
sudo -u mavlink-agent /usr/bin/mavlink-device-agent video --check --config /etc/mavlink-device-agent/video.yaml
journalctl -u mavlink-device-agent-video -f
```

## Notes

- MAVLink unit `mavlink-device-agent` is unchanged. Restarting the video unit must not touch it.
- Streamid needs **no credentials** with Phase 1 DEV MediaMTX (`authMethod: internal`, user `any`).
