# بسته‌بندی Agent (فاز ۳۰–۳۱)

باینری `linux/arm64` را روی Mac یا Linux میزبان بساز. ماژول Router هم‌جوار (`../mavlink-device-router-service`) باید در همین درخت ریپو باشد.

از ریشهٔ سرویس:

```text
./packaging/build-binary.sh
```

یا:

```text
make binary-arm64
```

خروجی: `dist/mavlink-device-agent` (ELF aarch64). این پوشه commit نمی‌شود.

نسخه از فایل ریشهٔ `VERSION` خوانده می‌شود.

فایل‌های آمادهٔ بسته (هنوز `.deb` ساخته نمی‌شود؛ آن کار فاز ۳۲ است):

| جزء | در ریپو | روی دستگاه |
|---|---|---|
| باینری | `dist/mavlink-device-agent` | `/usr/bin/mavlink-device-agent` |
| unit | `packaging/mavlink-device-agent.service` | `/lib/systemd/system/mavlink-device-agent.service` |
| نمونه | `packaging/agent.yaml.example` | `/usr/share/mavlink-device-agent/agent.yaml.example` |
| کانفیگ زنده | از روی example در نصب اول | `/etc/mavlink-device-agent/agent.yaml` |
| گواهی‌ها | ساخته نمی‌شوند | `/etc/mavlink-device-agent/certs/` |

سرویس با کاربر سیستم `mavlink-agent` (گروه مکمل `dialout`) اجرا می‌شود. ساخت این کاربر کار `postinst` فاز ۳۲ است. روی آپدیت، `agent.yaml` موجود دست نمی‌خورد (`config` / `noreplace`).
