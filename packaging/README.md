# بسته‌بندی Agent + Video (Pi)

نصب یکپارچه روی Raspberry Pi: [`OPS.md`](OPS.md).

از ریشهٔ سرویس:

```text
make binary-arm64   # یا ./packaging/build-binary.sh
make deb            # mavlink-device-agent + video در یک .deb
make dist-pi        # dist/mavlink-device-agent-<VERSION>.zip
```

پیش‌نیاز deb: `nfpm` در `PATH` — https://nfpm.goreleaser.com/install/

خروجی `make dist-pi`:

```text
dist/mavlink-device-agent-<VERSION>.zip
  mavlink-device-agent_<VERSION>_arm64.deb
  installer/install.sh
  installer/VERSION
```

نسخه از فایل ریشهٔ `VERSION` خوانده می‌شود. `dist/` commit نمی‌شود.

| جزء | مسیر روی دستگاه |
|---|---|
| باینری MAVLink | `/usr/bin/mavlink-device-agent` |
| باینری video | `/usr/bin/mavlink-device-agent-video` |
| unit MAVLink | `/lib/systemd/system/mavlink-device-agent.service` |
| unit video | `/lib/systemd/system/mavlink-device-agent-video.service` |
| کانفیگ / گواهی | `/etc/mavlink-device-agent/` |

`postinst` کاربر `mavlink-agent` را می‌سازد و فقط unitِ agent را `enable` می‌کند (بدون `start`؛ video را enable نمی‌کند). انتخاب نهایی enable/start با `installer/install.sh` است.

تست نصب‌کننده:

```text
make test-installer
make shellcheck-installer
```
