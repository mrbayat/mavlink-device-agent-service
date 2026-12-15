# عملیات Agent + Video روی Raspberry Pi

یک بستهٔ نرم‌افزار و یک installer. ساخت: [`README.md`](README.md).

## الف) پیش‌نیاز

- Raspberry Pi OS / Debian **arm64** (`dpkg --print-architecture`)
- دسترسی `sudo`
- فایل نرم‌افزار `mavlink-device-agent-<VERSION>.zip` (یا پوشهٔ Connection Package که آن zip را کنار `agent.yaml` و PEMها دارد)
- هویت دستگاه: `agent.yaml`، `ca.pem`، `client.pem`، `client.key` (و اختیاری `video.yaml`)
- DNS یا در lab در صورت نیاز خط `/etc/hosts` برای `mavlink.router.oracium.ir`
- خروجی شبکه به `mavlink.router.oracium.ir:8086` (TCP؛ اگر از gateway می‌روید همان پاس‌تروی TCP)

گواهی از تیم امنیت / Management برای همان `id` دریافت می‌شود. مرجع HTTP مدیریت (develop): `mavlink.oracium.ir`. بستهٔ نرم‌افزار PEM ندارد.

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
sudo ./installer/install.sh --check
```

اگر نصب قبلی باشد، installer جدول نسخه/`id` را نشان می‌دهد و فقط با `YES` (یا `--yes`) پاک‌سازی کامل و نصب مجدد می‌کند.

از بستهٔ Management کافی است در پوشهٔ `dm_link` بزنی `sudo bash ./install.sh`؛ آن اسکریپت همین installer را از داخل zip اجرا می‌کند.

بعد از نصب، منو بدون پوشهٔ بسته هم در دسترس است (وضعیت، لاگ، restart، stop، حذف):

```text
sudo mavlink-device-agent-setup
sudo mavlink-device-agent-setup --status
```

نصب دوربین به `video.yaml` داخل بسته نیاز دارد (Management آن را می‌سازد). بسته‌ای که `video.yaml` ندارد فقط «MAVLink only» نصب می‌شود.

بستهٔ GStreamer فقط وقتی camera انتخاب شود با `apt` نصب می‌شود (وابستگی سخت deb نیست). اگر `unzip` / `openssl` / `python3-yaml` نباشند، installer قبل از حذف نصب قبلی آن‌ها را با apt نصب می‌کند.

## ج) مسیرها

- باینری‌ها: `/usr/bin/mavlink-device-agent`, `/usr/bin/mavlink-device-agent-video`
- کانفیگ/گواهی: `/etc/mavlink-device-agent/`
- unitها: `/lib/systemd/system/mavlink-device-agent*.service`
- قانون udev: `/etc/udev/rules.d/78-mavlink-device-agent.rules` (نصب‌کننده می‌سازد و با حذف پاک می‌شود)

`ModemManager` هر دستگاه USB سریال تازه را با فرمان‌های AT امتحان می‌کند و در آن مدت پورت را نگه می‌دارد (روی Pixhawk 6C حدود ۲۰ ثانیه اندازه‌گیری شد). نصب‌کننده شناسهٔ USB کنترلر پرواز را برمی‌دارد و با این قانون به ModemManager می‌گوید به آن دست نزند. قانون از دفعهٔ بعدی که کنترلر پرواز وصل شود اثر دارد. اگر کنترلر پرواز با مدل دیگری عوض شد، یک بار Restart از منو کافی است.

پس از حذف کامل (`Remove everything`)، کاربر سیستم `mavlink-agent` باقی می‌ماند.

`video.yaml` را Management می‌سازد: bitrate 1 Mbps، SRT latency 400 ms، gop 20، queue 500 ms، پورت‌های 8890 / 8443.

### SRT latency rule of thumb

Set `srt.latency_ms` ≈ **2.5–4 × `srt_rtt_ms`**. Over the internet this deployment measured RTT ≈ 150 ms and 1–4 % uplink loss; `120` was too short for retransmits and the picture broke, **`400` was clean**. Higher latency adds that much picture delay.

## د) مشاهده

```text
sudo systemctl status mavlink-device-agent mavlink-device-agent-video
sudo journalctl -u mavlink-device-agent -u mavlink-device-agent-video -f
sudo ./installer/install.sh --status
```

موفقیت MAVLink:

- خط `event=connected id=<id>`
- هر حدود ۱۰ ثانیه `event=status service=agent sent=… dropped=… reconnects=…`
- اگر کنترلر پرواز هنگام شروع وصل نباشد، سرویس بالا می‌ماند و هر چند ثانیه `event=link_open_failed` می‌نویسد؛ با وصل شدن آن `event=link_opened` می‌آید و نیازی به restart نیست
- خطای TLS تکراری در journal نباشد

### Status line (video)

Every `status_interval` (10 s): state, fps, app bytes/s, `srt_connected`, `srt_rtt_ms`, interval loss/retrans, `srt_send_buf`, reconnects, `auth=`, `token_errors`, `bitrate_bps` (the encoder target right now), `adaptive`.

### Adaptive bitrate

With `encoder.adaptive: true` the encoder target moves between `encoder.min_bitrate_bps` (default 300000) and `encoder.bitrate_bps`. Every change is one line:

`event=bitrate_change from=2000000 to=1200000 reason=rtt srt_rtt_ms=… rtt_base_ms=… send_buf_ms=… loss_pct=…`

| `reason` | Meaning |
|---|---|
| `rtt` | Round-trip time rose well above what was usual in the last minute (`rtt_base_ms`, the lower quartile). A link whose delay is high or unsteady for other reasons is not answered with a worse picture |
| `buffer` | More video is waiting unacknowledged than `srt.latency_ms` allows; the picture is breaking |
| `loss` | 5 % or more of the packets were reported lost (15 % cuts harder) |
| `disconnected` | The SRT connection is down |
| `recovered` | 5 s without any of the above: one step up (a twentieth of `bitrate_bps`) |

A sign must last before it counts: 3 s in a row, or 2 s when it is strong. A stall of a second, as Wi-Fi and radio links have whatever is sent, changes nothing. Then the cut is to 80 % (60 % when the sign is strong or the connection is down), at most once every 3 s. From the floor back to the top takes about a minute and a half on a healthy link. To switch it off on one Pi: set `adaptive: false` in `/etc/mavlink-device-agent/video.yaml` and restart `mavlink-device-agent-video` (the next install from a package turns it on again).

## هـ) عیب‌یابی uplink ویدیو

| Symptom | Meaning | Action |
|---|---|---|
| `srt_rtt_ms` keeps rising (seconds) | Send queue building on a slow link | With `adaptive=true` the bitrate comes down by itself (look for `bitrate_change`); otherwise lower `encoder.bitrate_bps`, restart unit |
| `srt_interval_loss` ≈ packets sent in the interval | Almost everything needs ARQ / is dropped | Lower bitrate; check LTE/Wi-Fi |
| `srt_send_buf` stuck in hundreds of KB | >1 s of video buffered in SRT | Same as above; if `bitrate_bps` is already at the floor the link cannot carry video at all |
| Grey / broken picture with moderate loss | `latency_ms` too low for RTT | Raise latency (see rule of thumb) |

```bash
sudo systemctl restart mavlink-device-agent-video
sudo journalctl -u mavlink-device-agent-video -f
```

## و) چک‌لیست عیب‌یابی MAVLink

- DNS یا `server_name` با SAN گواهی **سرور Router** یکی نیست
- پورت `8086` بسته است یا به‌جای TCP پاس‌ترو، HTTP اشتباه زده شده
- ساعت سیستم Pi خیلی منحرف است (TLS)
- فایل‌های cert برای کاربر `mavlink-agent` خوانا نیستند (permission)
- `id` با گواهی کلاینت جور نیست (CN باید با `id` یکی باشد)
- سریال: device اشتباه، نبودن در گروه `dialout`، یا baud غلط؛ برای `link.mode: serial` دقیقاً یک دستگاه tty لازم است
- سرویس enable است ولی cert خالی → fail در boot؛ بعد از گذاشتن cert باید `start` / `restart`
- اگر توکن video-control 200 نباشد، نصب تمام می‌شود ولی با بلوک `NOT VERIFIED` و کد خروج 2
- نبودن دوربین فقط هشدار است؛ سرویس در `waiting_camera` می‌ماند

Unit ویدیو `SupplementaryGroups=dialout video` دارد؛ کاربر `mavlink-agent` عمداً به گروه `video` اضافه نمی‌شود تا پروسهٔ MAVLink آن گروه را نگیرد.

## ز) خارج از مسئولیت این سند

- ساخت deb/zip: [`README.md`](README.md)
- CI publish: فاز ۳۴
- صدور خودکار cert از Management API: گواهی را از تیم امنیت / Management برای همان `id` بگیر
