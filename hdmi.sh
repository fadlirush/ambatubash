#!/usr/bin/env bash
set -euo pipefail

MODE="1920x1080@60D"
INSTALL_XFCE=1
SET_LIGHTDM=1
PORT_OVERRIDE=""

usage() {
  cat <<'EOF'
Usage: sudo ./setup-headless-remote.sh [options]
  --port <NAME>      Paksa nama konektor DRM (contoh: HDMI-A-1)
  --mode <MODE>      Resolusi & flag kernel (default: 1920x1080@60D)
  --no-xfce          Lewati instalasi xserver-xorg & xfce4
  --keep-gdm         Jangan set lightdm sebagai default display manager
  -h, --help         Tampilkan bantuan
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) PORT_OVERRIDE="${2:-}"; shift 2 ;;
    --mode) MODE="${2:-}"; shift 2 ;;
    --no-xfce) INSTALL_XFCE=0; shift ;;
    --keep-gdm) SET_LIGHTDM=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Opsi tidak dikenal: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Jalankan dengan sudo: sudo $0" >&2
  exit 1
fi

detect_port() {
  if [[ -n "$PORT_OVERRIDE" ]]; then
    echo "$PORT_OVERRIDE"
    return 0
  fi

  local found=""
  for p in /sys/class/drm/card*-*/status; do
    [[ -f "$p" ]] || continue
    if [[ "$(cat "$p")" == "connected" ]]; then
      local name
      name="$(basename "$(dirname "$p")")"
      found="${name#card*-}"
      break
    fi
  done

  if [[ -z "$found" ]]; then
    for p in /sys/class/drm/card*-HDMI-A-1/status; do
      [[ -f "$p" ]] && { found="HDMI-A-1"; break; }
    done
  fi

  echo "${found:-HDMI-A-1}"
}

PORT="$(detect_port)"
PARAM="video=${PORT}:${MODE}"
echo "[INFO] Target konektor: $PORT | Parameter GRUB: $PARAM"

if [[ "$INSTALL_XFCE" -eq 1 ]]; then
  echo "[INFO] Menginstal Xorg & XFCE..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y xserver-xorg xfce4 xfce4-goodies
  if [[ "$SET_LIGHTDM" -eq 1 ]] && command -v lightdm >/dev/null 2>&1; then
    echo "/usr/sbin/lightdm" > /etc/X11/default-display-manager
    dpkg-reconfigure -f noninteractive lightdm || true
  fi
fi

GRUB_FILE="/etc/default/grub"
BACKUP_FILE="/etc/default/grub.bak.$(date +%Y%m%d%H%M%S)"
cp "$GRUB_FILE" "$BACKUP_FILE"
echo "[INFO] Backup GRUB disimpan ke: $BACKUP_FILE"

python3 - "$GRUB_FILE" "$PARAM" <<'PY'
import re, sys

path, param = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    content = f.read()

pattern = re.compile(r'^(GRUB_CMDLINE_LINUX_DEFAULT=)(["\'])(.*)\2\s*$', re.M)
m = pattern.search(content)

if m:
    prefix, quote, val = m.group(1), m.group(2), m.group(3)
    cleaned = re.sub(r'\bvideo=[^\s]+', '', val).strip()
    new_val = f"{cleaned} {param}".strip()
    content = pattern.sub(rf'{prefix}{quote}{new_val}{quote}', content, count=1)
else:
    content += f'\nGRUB_CMDLINE_LINUX_DEFAULT="{param}"\n'

with open(path, "w", encoding="utf-8") as f:
    f.write(content)
PY

echo "[INFO] Baris GRUB aktif:"
grep -E '^GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB_FILE"

echo "[INFO] Menjalankan update-grub..."
update-grub

echo "[SELESAI] Reboot manual dengan: sudo reboot"
echo "Setelah login (pilih sesi Xfce/X11 bila perlu), cek: echo \$XDG_SESSION_TYPE"