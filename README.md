# CS2 Turkey Ping Booster (Server Setup)

## One-line install on Turkey VPS (Ubuntu 22.04/24.04 or Debian 12)

```bash
curl -fsSL https://raw.githubusercontent.com/disslove199300/cs2-turkey-ping-booster/main/setup_server.sh | sudo bash
```

# راهنمای نصب و راه‌اندازی سرور ترکیه (CS2 Ping Reducer)

این فایل همراه اسکریپت خودکار [`setup_server.sh`](./setup_server.sh) است.

## ۱. آپلود و اجرای اسکریپت روی سرور ترکیه

با SSH به سرور ترکیه وصل شوید و دستور زیر را بزنید (فایل `setup_server.sh` را آپلود کنید یا با `nano` بسازید):

```bash
chmod +x setup_server.sh
sudo bash setup_server.sh
```

این اسکریپت به‌صورت خودکار انجام می‌دهد:
1. آپدیت سرور و نصب پیش‌نیازها (`iproute2`, `iptables`, `mtr-tiny`, `iperf3`, `ethtool`, `ufw`, `jq`, `wireguard-tools`).
2. بهینه‌سازی کرنل لینوکس (`/etc/sysctl.d/99-cs2-gaming.conf`):
   - فعال‌سازی **BBR + fq** برای حداقل Bufferbloat
   - افزایش بافرهای **UDP** تا 16MB
   - کاهش تاخیر صف کارت شبکه و افزایش `conntrack`
3. نصب **AmneziaWG** (روی Ubuntu) یا **WireGuard** با تولید پارامترهای ضدDPI.
4. نصب **UDPspeeder (`speederv2`)** روی پورت `4096/udp` برای حذف پکت‌لاس (FEC `10:2`).
5. نصب **udp2raw** روی پورت `443/tcp` با حالت **FakeTCP** برای عبور از محدودیت‌های ایرانسل و همراه اول.
6. ساخت فایل خروجی آماده برای نرم‌افزار دسکتاپ:
   - `/root/cs2-client-config.json`
   - `/root/cs2-awg-client.conf`

## ۲. اتصال به نرم‌افزار دسکتاپ
در پایان اجرا، یک متن **JSON** چاپ می‌شود. آن را کپی کنید و داخل نرم‌افزار اختصاصی در بخش **تنظیمات سرور ← ایمپورت کانفیگ (Import JSON)** پیست کنید و ذخیره بزنید.

## ۳. بررسی وضعیت سرویس‌ها روی سرور
```bash
systemctl status awg-quick@awg0 || systemctl status wg-quick@wg0
systemctl status cs2-udpspeeder
systemctl status cs2-udp2raw
sysctl net.ipv4.tcp_congestion_control
```

## ۴. تست روت سرور ترکیه تا Valve اروپا
```bash
mtr -rwzbc 20 155.133.226.68
```
