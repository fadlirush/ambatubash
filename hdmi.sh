#!/usr/bin/env bash
set -euo pipefail
umask 022

# ============================================================
# setup-headless-remote.sh
# Konfigurasi video= kernel via GRUB + opsional instal XFCE
# ============================================================

DEFAULT_MODE="1920x1080@60D"
MODE="$DEFAULT_MODE"
PORT_OVERRIDE=""
INSTALL_XFCE=1
SET_LIGHTDM=1
DRY_RUN=0
ACTION="apply"                # apply | remove | show | list

GRUB_FILE="/etc/default/grub"
LOG_FILE="/var/log/setup-headless-remote.log"
LOCK_FILE="/var/lock/setup-headless-remote.lock"
BACKUP_DIR="/var/backups/grub-headless"

die()  { echo "[!] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*" >&2; }

usage() {
  cat <<'EOF'
Usage: sudo ./setup-headless-remote.sh [options]

Actions:
  --show        Tampilkan konfigurasi GRUB, /proc/cmdline, DRM, dan DM saat ini
  --list        Daftar connector DRM (HDMI/DP/DVI) + status
  --remove      Hapus parameter video= untuk port target dari GRUB
  --dry-run     Tampilkan perubahan tanpa menulis ke GRUB

Options:
  --port <NAME>   Paksa konektor DRM (contoh: HDMI-A-1, DP-1). Default: auto
  --mode <MODE>   Resolusi@refresh + flag (default: 1920x1080@60D)
                  Flag 'D' = force digital output ON (berguna saat kabel
                  belum terpasang saat boot). Hilangkan 'D' jika kabel
                  selalu terpasang - lebih aman pada banyak GPU.
  --no-xfce       Lewati instalasi xserver-xorg & xfce4
  --keep-gdm      Jangan set lightdm sebagai display manager default
  -h, --help      Tampilkan bantuan
EOF
}

require_val() {
  [[ -n "${2:-}" && "${2}" != -* ]] || die "Opsi $1 membutuhkan nilai"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port)     require_val "$1" "${2:-}"; PORT_OVERRIDE="$2"; shift 2 ;;
    --mode)     require_val "$1" "${2:-}"; MODE="$2"; shift 2 ;;
    --no-xfce)  INSTALL_XFCE=0; shift ;;
    --keep-gdm) SET_LIGHTDM=0; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    --show)     ACTION=show; shift ;;
    --list)     ACTION=list; shift ;;
    --remove)   ACTION=remove; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) die "Opsi tidak dikenal: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Jalankan dengan sudo: sudo $0"

# --- Validators ---
validate_mode() {
  [[ "$1" =~ ^[0-9]{3,5}x[0-9]{3,5}@[0-9]{2,3}[A-Za-z]*$ ]] \
    || die "Mode tidak valid: $1 (contoh: 1920x1080@60D)"
}

validate_port() {
  [[ "$1" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Nama port tidak valid: $1"
}

# --- Lock (cegah 2 proses edit GRUB bersamaan) ---
mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -n 9 || die "Proses lain sedang berjalan (lock: $LOCK_FILE)"

# --- Log ---
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"
if (( $(stat -c%s "$LOG_FILE") > 5242880 )); then
  tail -n 1000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
fi
exec > >(tee -a "$LOG_FILE") 2>&1

# --- DRM helpers ---
list_ports() {
  local sf name status found=0
  printf "  %-22s %s\n" "CONNECTOR" "STATUS"
  printf "  %-22s %s\n" "---------" "------"
  shopt -s nullglob
  for sf in /sys/class/drm/card*-*/status; do
    [[ -f "$sf" ]] || continue
    name="${sf%/status}"; name="${name##*/card*-}"
    status="$(cat "$sf" 2>/dev/null || echo '?')"
    printf "  %-22s %s\n" "$name" "$status"
    found=1
  done
  shopt -u nullglob
  (( found )) || echo "  (tidak ada connector DRM terdeteksi)"
}

detect_port() {
  if [[ -n "$PORT_OVERRIDE" ]]; then
    echo "$PORT_OVERRIDE"; return 0
  fi

  local sf name status
  local connected=() fallback=()
  shopt -s nullglob
  for sf in /sys/class/drm/card*-*/status; do
    [[ -f "$sf" ]] || continue
    name="${sf%/status}"; name="${name##*/card*-}"
    case "$name" in eDP-*|LVDS-*|DSI-*) continue ;; esac
    fallback+=("$name")
    status="$(cat "$sf" 2>/dev/null || echo unknown)"
    [[ "$status" == "connected" ]] && connected+=("$name")
  done
  shopt -u nullglob

  local pick=""
  if (( ${#connected[@]} > 0 )); then
    for name in "${connected[@]}"; do
      [[ "$name" == HDMI-A-* ]] && { pick="$name"; break; }
    done
    if [[ -z "$pick" ]]; then
      for name in "${connected[@]}"; do
        [[ "$name" == DP-* ]] && { pick="$name"; break; }
      done
    fi
    [[ -z "$pick" ]] && pick="${connected[0]}"
  fi
  if [[ -z "$pick" ]] && (( ${#fallback[@]} > 0 )); then
    for name in "${fallback[@]}"; do
      [[ "$name" == HDMI-A-* ]] && { pick="$name"; break; }
    done
    [[ -z "$pick" ]] && pick="${fallback[0]}"
  fi
  echo "${pick:-HDMI-A-1}"
}

# --- GRUB editor (preserve video= untuk konektor lain) ---
edit_grub() {
  local param="$1" port="$2" op="$3"
  python3 - "$GRUB_FILE" "$param" "$port" "$op" <<'PY'
import re, sys

grub_file, param, port, op = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

try:
    with open(grub_file, "r", encoding="utf-8") as f:
        content = f.read()
except FileNotFoundError:
    print(f"[!] {grub_file} tidak ditemukan", file=sys.stderr)
    sys.exit(1)

pat = re.compile(r'^(GRUB_CMDLINE_LINUX_DEFAULT=)(["\'])(.*?)\2\s*$', re.M)
m = pat.search(content)

port_video = re.compile(rf'\bvideo={re.escape(port)}:[^\s"\']+')

def strip_port(v):
    v = port_video.sub('', v)
    return re.sub(r'\s+', ' ', v).strip()

if op == "remove":
    if not m:
        print("[INFO] GRUB_CMDLINE_LINUX_DEFAULT tidak ada; tidak ada yang dihapus.")
        sys.exit(0)
    prefix, q, val = m.group(1), m.group(2), m.group(3)
    new_val = strip_port(val)
    content = pat.sub(lambda mm: f'{prefix}{q}{new_val}{q}', content, count=1)
else:  # apply
    if m:
        prefix, q, val = m.group(1), m.group(2), m.group(3)
        cleaned = strip_port(val)
        new_val = f'{cleaned} {param}'.strip() if cleaned else param
        content = pat.sub(lambda mm: f'{prefix}{q}{new_val}{q}', content, count=1)
    else:
        if content and not content.endswith('\n'):
            content += '\n'
        content += f'GRUB_CMDLINE_LINUX_DEFAULT="{param}"\n'

with open(grub_file, "w", encoding="utf-8") as f:
    f.write(content)
PY
}

# --- Backup timestamped unik ---
backup_grub() {
  mkdir -p "$BACKUP_DIR"
  local bak="${GRUB_FILE}.bak.$(date +%Y%m%d-%H%M%S).$$"
  cp -a "$GRUB_FILE" "$bak"
  echo "$bak"
}

# --- Peringatkan nomodeset (membuat video= tidak berefek) ---
check_nomodeset() {
  if grep -qw nomodeset /proc/cmdline 2>/dev/null; then
    warn "nomodeset ada di /proc/cmdline. Parameter video= TIDAK akan berfungsi!"
    warn "Hapus 'nomodeset' dari GRUB_CMDLINE_LINUX_DEFAULT dan reboot dulu."
  fi
}

# --- Display manager ---
set_lightdm_default() {
  command -v lightdm >/dev/null 2>&1 || { warn "lightdm tidak terpasang; lewati pengaturan DM."; return 0; }
  echo "/usr/sbin/lightdm" > /etc/X11/default-display-manager
  echo "lightdm shared/default-x-display-manager select lightdm" | debconf-set-selections
  DEBIAN_FRONTEND=noninteractive dpkg-reconfigure lightdm || true
  ok "LightDM diset sebagai default display manager."
}

# --- Install XFCE ---
install_xfce() {
  info "Menginstal Xorg & XFCE..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=60 update -qq
  apt-get -o DPkg::Lock::Timeout=60 install -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    xserver-xorg xfce4 xfce4-goodies
}

# --- Actions ---
do_list() { list_ports; }

do_show() {
  echo "=== GRUB ==="
  grep -E '^GRUB_CMDLINE_LINUX(_DEFAULT)?=' "$GRUB_FILE" 2>/dev/null || echo "(tidak ada)"
  echo
  echo "=== /proc/cmdline (aktif saat ini) ==="
  cat /proc/cmdline
  echo
  echo "=== DRM connectors ==="
  list_ports
  echo
  echo "=== Display manager ==="
  [[ -f /etc/X11/default-display-manager ]] \
    && echo "  file : $(cat /etc/X11/default-display-manager)" \
    || echo "  file : (tidak ada)"
  systemctl get-default 2>/dev/null | sed 's/^/  target: /' || true
}

do_apply() {
  validate_mode "$MODE"

  local port param
  port="$(detect_port)"
  validate_port "$port"
  param="video=${port}:${MODE}"

  info "Target konektor : $port"
  info "Parameter GRUB  : $param"
  echo

  check_nomodeset

  # Backup
  local bak
  bak="$(backup_grub)"
  info "Backup GRUB     : $bak"

  # Dry-run: tampilkan perubahan tanpa apply
  if (( DRY_RUN )); then
    info "[DRY-RUN] Tidak menulis. Perubahan yang akan dilakukan:"
    echo "  + menambahkan '$param' ke GRUB_CMDLINE_LINUX_DEFAULT"
    echo "  + menghapus video=${port}:* lama (jika ada)"
    return 0
  fi

  if (( INSTALL_XFCE )); then
    install_xfce
    if (( SET_LIGHTDM )); then
      set_lightdm_default
    fi
  fi

  edit_grub "$param" "$port" apply

  info "Baris GRUB aktif:"
  grep -E '^GRUB_CMDLINE_LINUX(_DEFAULT)?=' "$GRUB_FILE" || echo "(kosong)"
  echo

  info "Menjalankan update-grub..."
  if ! update-grub >>"$LOG_FILE" 2>&1; then
    echo "[!] update-grub gagal. Output terakhir:"
    tail -20 "$LOG_FILE"
    die "Periksa /var/log/setup-headless-remote.log"
  fi
  ok "update-grub selesai."

  echo
  if grep -qF "$param" /proc/cmdline 2>/dev/null; then
    ok "Parameter sudah aktif di kernel saat ini."
  else
    echo "[REBOOT] Diperlukan agar parameter kernel aktif:"
    echo "         sudo reboot"
  fi
}

do_remove() {
  local port
  port="$(detect_port)"
  validate_port "$port"
  info "Menghapus video=${port}:* dari GRUB..."

  backup_grub >/dev/null
  if (( DRY_RUN )); then
    info "[DRY-RUN] Tidak menulis."
    return 0
  fi

  edit_grub "" "$port" remove
  grep -E '^GRUB_CMDLINE_LINUX(_DEFAULT)?=' "$GRUB_FILE" || echo "(kosong)"
  update-grub >>"$LOG_FILE" 2>&1 || die "update-grub gagal"
  ok "Selesai. Reboot agar perubahan aktif."
}

case "$ACTION" in
  list)   do_list ;;
  show)   do_show ;;
  apply)  do_apply ;;
  remove) do_remove ;;
esac