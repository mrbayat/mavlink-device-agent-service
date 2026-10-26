# mavlink-device-agent-service

برنامه دستگاه است. فریم MAVLink را از لینک محلی UDP یا سریال می‌خواند و با mTLS به Router وصل می‌شود.

پکیج `tunnel` را از ماژول هم‌جوار `mavlink-device-router-service` می‌گیرد. `go.mod` با `replace` به پوشه `../mavlink-device-router-service` اشاره می‌کند.

فرمان:

```text
go run ./cmd/agent --config configs/agent.example.yaml
```

تست:

```text
go test ./...
```
