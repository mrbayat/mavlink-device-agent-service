# OPS — install `agent video` on a Pi (dev / Phase 6b)

Does **not** modify `nfpm.yaml` or `install.sh` (Phase 10). Manual steps only.

## Prerequisites

- Phase 6a secured Video Service running on the Mac (`make up` in `mavlink-device-video-service`), with a policy snapshot that includes this DM Link.
- Pi packages: `python3-gi`, GStreamer plugins (same set as Phase 0 `camera-probe.sh --check`), `v4l-utils`.
- USB camera attached.
- Client certificates already installed under `/etc/mavlink-device-agent/certs/` (same files as the MAVLink agent).

## Certificate permissions (video unit user)

`User=mavlink-agent` on `mavlink-device-agent-video.service`. Packaging / `install.sh` installs:

- directory `/etc/mavlink-device-agent/certs` mode **0750**, owner **mavlink-agent:mavlink-agent**
- `ca.pem`, `client.pem`, `client.key` mode **0640**, owner **mavlink-agent**

The video unit **can read `client.key`**. No packaging change is required.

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
# Edit:
#   srt.address → Mac LAN IP:8890
#   srt.streamid → publish:dm/<THIS DM LINK id from agent.yaml>/cam0
#   auth.token_url → https://<Mac LAN IP>:8443/v1/token
#   auth.ca_file/cert_file/key_file → leave defaults (same as MAVLink)
sudo nano /etc/mavlink-device-agent/video.yaml

sudo cp packaging/mavlink-device-agent-video.service /lib/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now mavlink-device-agent-video
```

## Check

```bash
sudo -u mavlink-agent /usr/bin/mavlink-device-agent video --check --config /etc/mavlink-device-agent/video.yaml
# Expect: OK token publish HTTP 200 (never prints the token)
journalctl -u mavlink-device-agent-video -f
# Grep: event=token_denied / token_unavailable / token_error; never a raw token value
```

## Open stack (DEV ONLY)

Set `auth.mode: none` and use the Phase 1 open MediaMTX (`make up-open`). Logs `auth disabled — DEV ONLY`.

## Notes

- MAVLink unit `mavlink-device-agent` is unchanged. Restarting the video unit must not touch it.
- Streamid in config stays bare `publish:dm/<id>/cam0`. The process appends `:token:<token>` only on the wire.
