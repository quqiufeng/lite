#!/bin/sh
# 常驻 USB 插拔监视：dmesg 新行 + 每 2s 的 lsusb / 声卡快照
# 日志落在 $HOME（盒子 /root，本机 /home/xxx）；LOG 可覆盖。
: "${HOME:=/root}"
LOG="${USBWATCH_LOG:-$HOME/usbwatch.log}"
: > "$LOG"
dmesg -W 2>/dev/null | grep -iE 'usb [0-9]|new .*speed USB|New USB device|disconnect|snd-usb|audio|descriptor|cannot enable' \
  | while read -r l; do echo "[dmesg] $l" >> "$LOG"; done &
while :; do
  s=$(lsusb | grep -v 'root hub' | md5sum | cut -d' ' -f1)
  if [ "$s" != "$last" ]; then
    echo "=== $(date +%H:%M:%S) USB 设备变化:" >> "$LOG"
    lsusb | grep -v 'root hub' >> "$LOG"
    arecord -l 2>&1 | grep '^card' >> "$LOG"
    last=$s
  fi
  sleep 2
done
