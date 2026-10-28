# بستهٔ هویت per-device

بستهٔ `.deb` گواهی ندارد. برای هر دستگاه یک آرشیو جدا بساز. **PEM واقعی را در git نگذار.**

نام فایل:

```text
device-<id>-certs.tar.gz
```

محتوا (سه فایل در ریشهٔ tar، بدون پوشهٔ تو در تو):

```text
ca.pem
client.pem
client.key
```

ساخت روی میزبان (از پوشه‌ای که فقط همین سه فایل را دارد):

```text
tar -czf device-<id>-certs.tar.gz ca.pem client.pem client.key
```

نصب روی Pi:

```text
sudo tar -C /etc/mavlink-device-agent/certs -xzf device-<id>-certs.tar.gz
sudo chown -R mavlink-agent:mavlink-agent /etc/mavlink-device-agent/certs
sudo chmod 0750 /etc/mavlink-device-agent/certs
sudo chmod 0640 /etc/mavlink-device-agent/certs/*
```

یا اسکریپت [`../scripts/install-device-certs.sh`](../scripts/install-device-certs.sh).

`id` داخل `agent.yaml` باید با همین دستگاه و گواهی کلاینت یکی باشد. جزئیات عملیات: [`../OPS.md`](../OPS.md).
