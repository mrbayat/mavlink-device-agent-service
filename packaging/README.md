# بسته‌بندی Agent (فاز ۳۰–۳۲)

باینری `linux/arm64` و بستهٔ `.deb` را روی Mac یا Linux میزبان بساز. ماژول Router هم‌جوار (`../mavlink-device-router-service`) باید در همین درخت ریپو باشد.

پیش‌نیاز deb: باینری `nfpm` در `PATH`  
نصب: https://nfpm.goreleaser.com/install/

از ریشهٔ سرویس:

```text
./packaging/build-binary.sh
make binary-arm64
```

```text
./packaging/build-deb.sh
make deb
```

خروجی:

- `dist/mavlink-device-agent` (ELF aarch64)
- `dist/mavlink-device-agent_<VERSION>_arm64.deb`

`dist/` commit نمی‌شود. نسخه از فایل ریشهٔ `VERSION` خوانده می‌شود.

| جزء | در ریپو | روی دستگاه |
|---|---|---|
| باینری | `dist/mavlink-device-agent` | `/usr/bin/mavlink-device-agent` |
| unit | `packaging/mavlink-device-agent.service` | `/lib/systemd/system/mavlink-device-agent.service` |
| نمونه | `packaging/agent.yaml.example` | `/usr/share/mavlink-device-agent/agent.yaml.example` |
| کانفیگ زنده | از روی example در نصب اول | `/etc/mavlink-device-agent/agent.yaml` |
| گواهی‌ها | ساخته نمی‌شوند | `/etc/mavlink-device-agent/certs/` |

`postinst` کاربر سیستم `mavlink-agent` (گروه مکمل `dialout` در صورت وجود) را می‌سازد و سرویس را `enable` می‌کند، بدون `start`. روی آپدیت، `agent.yaml` موجود دست نمی‌خورد (`config` / `noreplace`). روی `purge` فقط unit را `disable` می‌کند؛ کاربر و گواهی‌ها پاک نمی‌شوند.

بعد از `dpkg -i`، cert را در `/etc/mavlink-device-agent/certs/` بگذار، `id` را در `agent.yaml` ویرایش کن، سپس `systemctl start mavlink-device-agent`. جزئیات عملیات فاز ۳۳ است.
