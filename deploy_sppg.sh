#!/usr/bin/env bash
set -euo pipefail
umask 077

# --- Default Konfigurasi ---
SETUP_URL="${SETUP_URL:-https://vpn-cctv.bgn.go.id/setup-linux}"
TARGET_IP="${TARGET_IP:-10.128.0.3}"
DVR_IP="${DVR_IP:-}"
RTSP_PORT="${RTSP_PORT:-554}"
FORCE_REINSTALL=false
SKIP_WATCHDOG=false
LOG_FILE="/var/log/bgn-deploy.log"
WATCHDOG_SCRIPT="/usr/local/bin/bgn-watchdog.sh"
WATCHDOG_LOG="/var/log/bgn-watchdog.log"
WATCHDOG_CONFIG="/etc/default/bgn-watchdog"
WATCHDOG_BACKUP_DIR="/var/backups/bgn-watchdog"
TMP_SCRIPT=""

cleanup() {
  [[ -n "${TMP_SCRIPT:-}" && -f "$TMP_SCRIPT" ]] && rm -f "$TMP_SCRIPT"
}
trap cleanup EXIT

die() { echo "[!] $*" >&2; exit 1; }

usage() {
  cat <<EOF
Penggunaan: sudo $0 [opsi]

Opsi:
  -t, --target-ip <IP>     IP Server BGN Pusat untuk uji ping (default: 10.128.0.3)
  -d, --dvr-ip <IP>        IP Lokal DVR/NVR untuk uji ping, port RTSP & watchdog (opsional)
  -p, --rtsp-port <PORT>   Port RTSP DVR/NVR (default: 554)
  -u, --url <URL>          URL skrip setup VPN BGN (wajib HTTPS)
  -f, --force              Paksa jalankan ulang setup VPN meski Tailscale sudah aktif
  --skip-watchdog          Lewati pembuatan systemd timer watchdog
  -h, --help               Tampilkan bantuan ini
EOF
  exit 0
}

validate_ip() {
  local ip="$1" name="$2"
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "$name tidak valid (IPv4): $ip"
  local IFS='.' o1 o2 o3 o4 o
  read -r o1 o2 o3 o4 <<< "$ip"
  for o in "$o1" "$o2" "$o3" "$o4"; do
    (( 10#$o >= 0 && 10#$o <= 255 )) || die "$name tidak valid (oktet di luar 0-255): $ip"
  done
}

validate_port() {
  local p="$1"
  [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 )) \
    || die "Port tidak valid: $p"
}

require_value() {
  local opt="$1" val="${2:-}"
  [[ -n "$val" && "$val" != -* ]] || die "Opsi $opt membutuhkan sebuah nilai"
}

# --- Parsing Argumen CLI ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    -t|--target-ip)  require_value "$1" "${2:-}"; TARGET_IP="$2"; shift 2 ;;
    -d|--dvr-ip)     require_value "$1" "${2:-}"; DVR_IP="$2";    shift 2 ;;
    -p|--rtsp-port)  require_value "$1" "${2:-}"; RTSP_PORT="$2"; shift 2 ;;
    -u|--url)        require_value "$1" "${2:-}"; SETUP_URL="$2"; shift 2 ;;
    -f|--force)      FORCE_REINSTALL=true; shift ;;
    --skip-watchdog) SKIP_WATCHDOG=true;   shift ;;
    -h|--help)       usage ;;
    *) echo "[!] Argumen tidak dikenal: $1" >&2; usage; exit 1 ;;
  esac
done

validate_ip "$TARGET_IP" "TARGET_IP"
[[ -n "$DVR_IP" ]] && validate_ip "$DVR_IP" "DVR_IP"
validate_port "$RTSP_PORT"

[[ "$SETUP_URL" == https://* ]] || die "SETUP_URL harus HTTPS: $SETUP_URL"

[[ $EUID -eq 0 ]] || die "Jalankan skrip ini sebagai root: sudo $0"

# Rotasi log deploy jika > 5MB
if [[ -f "$LOG_FILE" ]] && (( $(stat -c%s "$LOG_FILE") > 5242880 )); then
  tail -n 1000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
fi

exec > >(tee -a "$LOG_FILE") 2>&1
echo "=========================================================="
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Memulai Deployment & Watchdog SPPG BGN"
echo "=========================================================="

# --- 1. Dependensi ---
ensure_deps() {
  command -v apt-get >/dev/null 2>&1 \
    || die "apt-get tidak ditemukan. Skrip ini membutuhkan Debian/Ubuntu."

  local missing=()
  for pkg in curl wget iproute2 iputils-ping ffmpeg ca-certificates; do
    case "$pkg" in
      curl)          command -v curl    >/dev/null || missing+=("curl") ;;
      wget)          command -v wget    >/dev/null || missing+=("wget") ;;
      iproute2)      command -v ip      >/dev/null || missing+=("iproute2") ;;
      iputils-ping)  command -v ping    >/dev/null || missing+=("iputils-ping") ;;
      ffmpeg)        command -v ffprobe >/dev/null || missing+=("ffmpeg") ;;
      ca-certificates) [[ -d /etc/ssl/certs ]] || missing+=("ca-certificates") ;;
    esac
  done
  if ! command -v sshd >/dev/null 2>&1 && [[ ! -x /usr/sbin/sshd ]]; then
    missing+=("openssh-server")
  fi

  if (( ${#missing[@]} > 0 )); then
    echo "[*] Menginstal dependensi: ${missing[*]}"
    apt-get -o DPkg::Lock::Timeout=60 update -qq
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y -qq "${missing[@]}"
  else
    echo "[OK] Semua dependensi dasar sudah terpenuhi."
  fi

  if command -v sshd >/dev/null 2>&1 || [[ -x /usr/sbin/sshd ]]; then
    systemctl enable --now ssh >/dev/null 2>&1 \
      || systemctl enable --now sshd >/dev/null 2>&1 || true
  fi
}
ensure_deps

# --- 2. Instalasi VPN BGN ---
# Cek kesiapan Tailscale: bukan hanya daemon hidup, tapi sudah login (ada IP)
tailscale_ready() {
  command -v tailscale >/dev/null 2>&1 || return 1
  local ip
  ip=$(tailscale ip -4 2>/dev/null | head -n1) || return 1
  [[ -n "$ip" ]]
}

if tailscale_ready && [[ "$FORCE_REINSTALL" == false ]]; then
  echo "[OK] Tailscale aktif & sudah login. Melewati instalasi (gunakan -f untuk memaksa)."
else
  echo "[*] Mengunduh skrip setup VPN BGN dari $SETUP_URL ..."
  TMP_SCRIPT=$(mktemp /tmp/bgn-setup.XXXXXX.sh)
  curl -fsSL --proto '=https' --tlsv1.2 \
       --connect-timeout 15 --max-time 180 \
       --retry 3 --retry-delay 2 --retry-all-errors \
       "$SETUP_URL" -o "$TMP_SCRIPT"
  bash "$TMP_SCRIPT"
fi

if systemctl list-unit-files tailscaled.service --no-legend >/dev/null 2>&1; then
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
fi

# --- 3. Status Jaringan ---
echo -e "\n=== Status Interface Jaringan ==="
ip -brief a || true
echo -e "\n=== Routing ==="
ip route || true

echo -e "\n=== Status Tailscale ==="
if command -v tailscale >/dev/null 2>&1; then
  tailscale status || true
else
  die "Binary tailscale tidak ditemukan. Pastikan proses setup berhasil."
fi

# --- 4. Uji Koneksi ke Server Pusat (ICMP + fallback TCP) ---
reachable() {
  local host="$1"
  ping -c 2 -W 2 "$host" >/dev/null 2>&1 && return 0
  local port
  for port in 22 443; do
    timeout 2 bash -c "</dev/tcp/$host/$port" 2>/dev/null && return 0
  done
  return 1
}

echo -e "\n=== Uji Koneksi ke Server Pusat ($TARGET_IP) ==="
PING_OK=false
for i in {1..5}; do
  if reachable "$TARGET_IP"; then PING_OK=true; break; fi
  echo "[*] Percobaan $i/5 menunggu tunnel VPN stabil..."
  sleep 3
done
[[ "$PING_OK" == true ]] || die "Server Pusat ($TARGET_IP) tidak merespons setelah 5 percobaan."
echo "[OK] Terhubung ke Server Pusat ($TARGET_IP)."

# --- 5. Uji DVR/NVR Lokal (opsional) ---
if [[ -n "$DVR_IP" ]]; then
  echo -e "\n=== Uji Koneksi ke DVR/NVR Lokal ($DVR_IP:$RTSP_PORT) ==="
  if ping -c 2 -W 2 "$DVR_IP" >/dev/null 2>&1; then
    echo "[OK] IP Lokal DVR ($DVR_IP) terjangkau."
    if timeout 3 bash -c "</dev/tcp/$DVR_IP/$RTSP_PORT" 2>/dev/null; then
      echo "[OK] Port RTSP ($RTSP_PORT) pada DVR terbuka."
    else
      echo "[PERINGATAN] IP DVR merespons ping, tetapi port RTSP $RTSP_PORT tertutup."
    fi
  else
    echo "[PERINGATAN] IP Lokal DVR ($DVR_IP) tidak terjangkau."
  fi
fi

# --- 6. Watchdog ---
install_watchdog() {
  echo -e "\n=== Memasang BGN Watchdog Auto-Reconnect ==="

  mkdir -p "$WATCHDOG_BACKUP_DIR" "$(dirname "$WATCHDOG_CONFIG")"
  if [[ -f "$WATCHDOG_SCRIPT" ]]; then
    local backup="${WATCHDOG_BACKUP_DIR}/bgn-watchdog.$(date +%Y%m%d-%H%M%S).sh"
    cp -a "$WATCHDOG_SCRIPT" "$backup" || true
    echo "[*] Backup watchdog lama: $backup"
  fi

  # Konfigurasi dipisah agar mudah diubah tanpa edit script
  cat > "$WATCHDOG_CONFIG" <<EOF
# Konfigurasi BGN Watchdog — dibuat oleh deploy-sppg-bgn.sh
TARGET_INET="8.8.8.8"
BGN_CENTER="$TARGET_IP"
NVR_IP="$DVR_IP"
LOG_FILE="$WATCHDOG_LOG"
TS_MAX_FAILS=3
EOF
  chmod 644 "$WATCHDOG_CONFIG"

  # Script watchdog: quoted heredoc agar tidak ada ekspansi tak sengaja
  cat > "$WATCHDOG_SCRIPT" <<'WATCHDOG_EOF'
#!/usr/bin/env bash
# BGN SPPG Watchdog — Auto-Reconnect (jangan pakai set -e di sini)

CONFIG_FILE="/etc/default/bgn-watchdog"
[[ -r "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

: "${TARGET_INET:=8.8.8.8}"
: "${BGN_CENTER:=}"
: "${NVR_IP:=}"
: "${LOG_FILE:=/var/log/bgn-watchdog.log}"
: "${TS_MAX_FAILS:=3}"

STATE_DIR="/var/lib/bgn-watchdog"
mkdir -p "$STATE_DIR"
TS_FAIL_COUNTER="$STATE_DIR/tailscale-fail-count"
LOCK_FILE="$STATE_DIR/watchdog.lock"

exec 9>"$LOCK_FILE"
flock -n 9 || exit 0   # cegah eksekusi paralel

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG_FILE"; }

# Rotasi log jika > 5MB
if [[ -f "$LOG_FILE" ]] && (( $(stat -c%s "$LOG_FILE") > 5242880 )); then
  tail -n 1000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
fi

# 1. Cek koneksi internet dasar (beberapa target agar tahan blokir ICMP)
inet_ok=0
for t in "$TARGET_INET" 1.1.1.1 9.9.9.9; do
  ping -c 2 -W 3 "$t" >/dev/null 2>&1 && { inet_ok=1; break; }
done

if (( ! inet_ok )); then
  log "[WARN] Internet dasar tidak merespons, mencoba reload jaringan..."
  if command -v netplan >/dev/null 2>&1 && compgen -G "/etc/netplan/*.yaml" >/dev/null; then
    netplan generate >/dev/null 2>&1 || true
    netplan apply    >/dev/null 2>&1 || true
  fi
  sleep 5
fi

# 2. Pastikan tailscaled aktif
if ! systemctl is-active --quiet tailscaled; then
  log "[WARN] tailscaled tidak aktif, memulai ulang..."
  systemctl restart tailscaled || log "[ERROR] Gagal restart tailscaled"
  sleep 5
fi

# 3. Cek koneksi ke BGN Center; reconnect jika gagal berulang
if [[ -n "$BGN_CENTER" ]]; then
  if ping -c 2 -W 2 "$BGN_CENTER" >/dev/null 2>&1; then
    rm -f "$TS_FAIL_COUNTER"
  else
    fails=0
    [[ -f "$TS_FAIL_COUNTER" ]] && fails=$(cat "$TS_FAIL_COUNTER" 2>/dev/null || echo 0)
    fails=$((fails + 1))
    echo "$fails" > "$TS_FAIL_COUNTER"
    log "[WARN] Ping ke BGN Pusat ($BGN_CENTER) gagal (berturut-turut: $fails)"

    if (( fails >= TS_MAX_FAILS )); then
      log "[INFO] Mencoba tailscale reconnect setelah $fails kegagalan..."
      if command -v tailscale >/dev/null 2>&1; then
        if ! tailscale up --reset >/dev/null 2>&1; then
          systemctl restart tailscaled || log "[ERROR] Restart tailscaled gagal"
        fi
      fi
      rm -f "$TS_FAIL_COUNTER"
    fi
  fi
fi

# 4. Cek NVR lokal
if [[ -n "$NVR_IP" ]] && ! ping -c 2 -W 2 "$NVR_IP" >/dev/null 2>&1; then
  log "[WARN] NVR lokal ($NVR_IP) tidak merespons!"
fi
WATCHDOG_EOF
  chmod 755 "$WATCHDOG_SCRIPT"
  chmod 600 "$WATCHDOG_LOG" 2>/dev/null || true

  cat > /etc/systemd/system/bgn-watchdog.service <<EOF
[Unit]
Description=BGN SPPG CCTV Gateway Watchdog Service
After=network-online.target tailscaled.service

[Service]
Type=oneshot
ExecStart=$WATCHDOG_SCRIPT
EOF

  cat > /etc/systemd/system/bgn-watchdog.timer <<'EOF'
[Unit]
Description=Jalankan BGN Watchdog setiap 2 menit

[Timer]
OnBootSec=1min
OnUnitActiveSec=2min
Unit=bgn-watchdog.service

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable bgn-watchdog.timer >/dev/null 2>&1 || true
  systemctl restart bgn-watchdog.timer
  echo "[OK] Watchdog aktif tiap 2 menit. Log: $WATCHDOG_LOG"
  echo "[OK] Konfigurasi: $WATCHDOG_CONFIG (bisa diubah tanpa edit script)."
}

if [[ "$SKIP_WATCHDOG" == false ]]; then
  install_watchdog
else
  echo -e "\n[*] Pemasangan watchdog dilewati (--skip-watchdog)."
fi

echo -e "\n[SELESAI] Deployment selesai. Log: $LOG_FILE"