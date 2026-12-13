# عملیات Agent + Video روی Raspberry Pi

یک بستهٔ نرم‌افزار و یک installer. ساخت: [`README.md`](README.md).

## الف) پیش‌نیاز

- Raspberry Pi OS / Debian **arm64**
- دسترسی `sudo`
- فایل نرم‌افزار `mavlink-device-agent-<VERSION>.zip` (یا پوشهٔ Connection Package که آن zip را کنار `agent.yaml` و PEMها دارد)
- هویت دستگاه: `agent.yaml`، `ca.pem`، `client.pem`، `client.key` (و اختیاری `video.yaml`)

## ب) نصب

در پوشه‌ای که هویت + zip را دارد:

```text
unzip mavlink-device-agent-<VERSION>.zip -d /tmp/mavlink-pkg
sudo /tmp/mavlink-pkg/installer/install.sh --package-dir "$PWD"
```

منو:

1. Install MAVLink + camera  
2. Install MAVLink only  
3. Install camera only  
4. Status / 5 Logs / 6 Restart / 7 Stop  
8. Remove everything  
9. Exit  

غیرتعاملی:

```text
sudo ./installer/install.sh --package-dir DIR --install all|mavlink|camera --yes
sudo ./installer/install.sh --status
sudo ./installer/install.sh --remove --yes
```

اگر نصب قبلی باشد، installer جدول نسخه/id را نشان می‌دهد و فقط با `YES` (یا `--yes`) پاک‌سازی کامل و نصب مجدد می‌کند.

بستهٔ GStreamer فقط وقتی camera انتخاب شود با `apt` نصب می‌شود (وابستگی سخت deb نیست).

## ج) مسیرها

- باینری‌ها: `/usr/bin/mavlink-device-agent`, `/usr/bin/mavlink-device-agent-video`
- کانفیگ/گواهی: `/etc/mavlink-device-agent/`
- unitها: `/lib/systemd/system/mavlink-device-agent*.service`

پس از حذف کامل (`Remove everything`)، کاربر سیستم `mavlink-agent` باقی می‌ماند.

## د) مشاهده

```text
sudo systemctl status mavlink-device-agent mavlink-device-agent-video
sudo journalctl -u mavlink-device-agent -u mavlink-device-agent-video -f
```

## هـ) عیب‌یابی

- CN گواهی کلاینت باید با `agent.yaml` `id` یکی باشد
- سریال: برای حالت‌های MAVLink دقیقاً یک دستگاه tty لازم است
- اگر توکن video-control 200 نباشد، نصب تمام می‌شود ولی با بلوک `NOT VERIFIED` و کد خروج 2
- نبودن دوربین فقط هشدار است؛ سرویس در `waiting_camera` می‌ماند
