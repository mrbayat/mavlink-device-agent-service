# بسته‌بندی Agent (فاز ۳۰)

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
