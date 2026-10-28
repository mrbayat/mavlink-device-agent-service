# عملیات Agent روی Raspberry Pi

از دریافت `.deb` تا سبز شدن تونل. ساخت بسته در [`README.md`](README.md) است. صدور خودکار گواهی از Management API در این سند نیست.

## الف) پیش‌نیاز

- Raspberry Pi OS / Debian **arm64**
- دسترسی `sudo`
- فایل `mavlink-device-agent_<VERSION>_arm64.deb`
- بستهٔ گواهی **همان دستگاه** و مقدار `id` (مثلاً `device-a`)
- DNS یا در lab در صورت نیاز خط `/etc/hosts` برای `mavlink.router.oracium.ir`
- خروجی شبکه به `mavlink.router.oracium.ir:8086` (TCP؛ اگر از gateway می‌روید همان پاس‌تروی TCP)

گواهی از تیم امنیت / Management برای همان `id` دریافت می‌شود. مرجع HTTP مدیریت (develop): `mavlink.oracium.ir`. بستهٔ نرم‌افزار PEM ندارد.

## ب) نصب نرم‌افزار

deb را روی Pi کپی کن، سپس:

```text
sudo dpkg -i mavlink-device-agent_<VERSION>_arm64.deb
```

`postinst` کاربر `mavlink-agent` را می‌سازد و سرویس را `enable` می‌کند؛ **`start` نمی‌کند.**

## ج) نصب هویت

قالب tar: [`device-bundle.example/README.md`](device-bundle.example/README.md)

```text
sudo tar -C /etc/mavlink-device-agent/certs -xzf device-<id>-certs.tar.gz
sudo chown -R mavlink-agent:mavlink-agent /etc/mavlink-device-agent/certs
sudo chmod 0750 /etc/mavlink-device-agent/certs
sudo chmod 0640 /etc/mavlink-device-agent/certs/*
```

یا:

```text
sudo ./packaging/scripts/install-device-certs.sh device-<id>-certs.tar.gz
```

مسیرهای قفل‌شده: `ca.pem`، `client.pem`، `client.key` زیر `/etc/mavlink-device-agent/certs/`.

## د) کانفیگ

ویرایش `/etc/mavlink-device-agent/agent.yaml`:

- `id` مطابق هویت Management و گواهی کلاینت
- develop مگر محیط دیگری اعلام شود:
  - `router: mavlink.router.oracium.ir:8086`
  - `server_name: mavlink.router.oracium.ir`
- `link`: UDP پیش‌فرض (`127.0.0.1:14550`) یا serial؛ برای سریال مثلاً `/dev/ttyUSB0` و baud `57600`. کاربر سرویس از قبل در گروه `dialout` است (اگر آن گروه روی سیستم باشد).

## هـ) اجرا و مشاهده

```text
sudo systemctl start mavlink-device-agent
sudo systemctl status mavlink-device-agent
sudo journalctl -u mavlink-device-agent -f
```

موفقیت:

- خط `event=connected id=<id>`
- هر حدود ۱۰ ثانیه `event=status service=agent sent=… dropped=… reconnects=…`
- خطای TLS تکراری در journal نباشد

سرویس را دستی `start` کن؛ `enable` از نصب کافی است و بدون cert در boot fail می‌شود.

## و) آپدیت نرم‌افزار

```text
sudo dpkg -i mavlink-device-agent_<NEWVERSION>_arm64.deb
```

`agent.yaml` و certها دست نمی‌خورند (`noreplace`). در صورت نیاز:

```text
sudo systemctl restart mavlink-device-agent
```

## ز) چک‌لیست عیب‌یابی

- DNS یا `server_name` با SAN گواهی **سرور Router** یکی نیست
- پورت `8086` بسته است یا به‌جای TCP پاس‌ترو، HTTP اشتباه زده شده
- ساعت سیستم Pi خیلی منحرف است (TLS)
- فایل‌های cert برای کاربر `mavlink-agent` خوانا نیستند (permission)
- `id` با گواهی کلاینت جور نیست
- سریال: device اشتباه، نبودن در گروه `dialout`، یا baud غلط
- سرویس enable است ولی cert خالی → fail در boot؛ بعد از گذاشتن cert باید `start` / `restart`

## ح) خارج از مسئولیت این سند

- ساخت deb: [`README.md`](README.md)
- CI publish: فاز ۳۴
- صدور خودکار cert از Management API: گواهی را از تیم امنیت / Management برای همان `id` بگیر
