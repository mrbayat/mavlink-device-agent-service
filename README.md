# mavlink-device-agent-service

برنامه دستگاه است. فریم MAVLink را از لینک محلی UDP یا سریال می‌خواند و با mTLS به Router وصل می‌شود.

پکیج `tunnel` را از ماژول هم‌جوار `mavlink-device-router-service` می‌گیرد. `go.mod` با `replace` به پوشه `../mavlink-device-router-service` اشاره می‌کند.

فرمان:

```text
go run ./cmd/agent
```

تنظیم اتصال در `configs/local-agent.yaml` است. سه فایل `ca.pem`، `client.pem` و `client.key` را در `certs/` بگذار؛ این پوشه در git نیست. `--config` هنوز مسیر دیگری را قبول می‌کند.

تست:

```text
go test ./...
```
