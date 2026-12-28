#!/usr/bin/env bash
set -euo pipefail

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
TMP_SCRIPT=""

# Bersihkan file sementara secara aman saat skrip keluar
cleanup() {
  if [[ -n "${TMP_SCRIPT:-}" && -f "$TMP_SCRIPT" ]]; then
    rm -f "$TMP_SCRIPT"
  fi
}
trap cleanup EXIT

usage() {
  cat <<EOF
Penggunaan: sudo $0 [opsi]

Opsi:
  -t, --target-ip <IP>     IP Server BGN Pusat untuk uji ping (default: 10.128.0.3)
  -d, --dvr-ip <IP>        IP Lokal DVR/NVR untuk uji ping, port RTSP & watchdog (opsional)
  -p, --rtsp-port <PORT>   Port RTSP DVR/NVR (default: 554)
  -u, --url <URL>          URL skrip setup VPN BGN
  -f, --force              Paksa jalankan ulang setup VPN meski Tailscale sudah aktif
  --skip-watchdog          Lewati pembuatan systemd timer watchdog
  -h, --help               Tampilkan bantuan ini
EOF
  exit 0
}

# --- Parsing Argumen CLI ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    -t|--target-ip)     TARGET_IP="$2"; shift 2 ;;
    -d|--dvr-ip)        DVR_IP="$2"; shift 2 ;;
    -p|--rtsp-port)     RTSP_PORT="$2"; shift 2 ;;
    -u|--url)           SETUP_URL="$2"; shift 2 ;;
    -f|--force)         FORCE_REINSTALL=true; shift ;;
    --skip-watchdog)    SKIP_WATCHDOG=true; shift ;;
    -h|--help)          usage ;;
    *) echo "[!] Argumen tidak dikenal: $1"; usage ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "[!] Jalankan skrip ini sebagai root: sudo $0"
  exit 1
fi

# Simpan seluruh output ke terminal sekaligus file log
exec > >(tee -a "$LOG_FILE") 2>&1
echo "=========================================================="
echo "[$(date '+%Y-%m-%d %H:%M:%S')] Memulai Deployment & Watchdog SPPG BGN"
echo "=========================================================="

# --- 1. Pastikan Dependensi Dasar Tersedia ---
ensure_deps() {
  local missing=()
  command -v curl    >/dev/null 2>&1 || missing+=("curl")
  command -v wget    >/dev/null 2>&1 || missing+=("wget")
  command -v ip      >/dev/null 2>&1 || missing+=("iproute2")
  command -v ping    >/dev/null 2>&1 || missing+=("iputils-ping")
  command -v ffprobe >/dev/null 2>&1 || missing+=("ffmpeg")
  if ! command -v sshd >/dev/null 2>&1 && [[ ! -x /usr/sbin/sshd ]]; then
    missing+=("openssh-server")
  fi
  [[ -d /etc/ssl/certs ]] || missing+=("ca-certificates")

  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "[*] Menginstal paket dependensi yang belum ada: ${missing[*]}..."
    apt-get -o DPkg::Lock::Timeout=60 update -qq
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y -qq "${missing[@]}"
  else
    echo "[OK] Semua dependensi dasar sudah terpenuhi."
  fi

  # Pastikan SSH aktif untuk remote maintenance
  if command -v sshd >/dev/null 2>&1 || [[ -x /usr/sbin/sshd ]]; then
    systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now sshd >/dev/null 2>&1 || true
  fi
}

ensure_deps

# --- 2. Instalasi VPN BGN (Idempoten & Aman untuk Input Interaktif) ---
TAILSCALE_READY=false
if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
  TAILSCALE_READY=true
fi

if [[ "$TAILSCALE_READY" == true && "$FORCE_REINSTALL" == false ]]; then
  echo "[OK] Tailscale sudah terpasang dan aktif. Melewati instalasi ulang (gunakan -f untuk memaksa)."
else
  echo "[*] Mengunduh skrip setup VPN BGN dari $SETUP_URL..."
  TMP_SCRIPT=$(mktemp /tmp/bgn-setup.XXXXXX.sh)
  curl -fsSL --retry 3 --retry-delay 2 "$SETUP_URL" -o "$TMP_SCRIPT"
  chmod +x "$TMP_SCRIPT"
  bash "$TMP_SCRIPT"
fi

# Pastikan service tailscaled otomatis jalan saat boot
if systemctl list-unit-files tailscaled.service --no-legend >/dev/null 2>&1; then
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
fi

# --- 3. Cek Status Jaringan & Tailscale ---
echo -e "\n=== Status Interface Jaringan ==="
ip -brief a

echo -e "\n=== Status Tailscale ==="
if command -v tailscale >/dev/null 2>&1; then
  tailscale status || true
else
  echo "[!] Binary tailscale tidak ditemukan. Pastikan proses setup di atas berhasil."
  exit 1
fi

# --- 4. Uji Koneksi ke Server Pusat (dengan Retry) ---
echo -e "\n=== Uji Koneksi ke Server Pusat ($TARGET_IP) ==="
PING_OK=false
for i in {1..5}; do
  if ping -c 2 -W 2 "$TARGET_IP" >/dev/null 2>&1; then
    PING_OK=true
    break
  fi
  echo "[*] Percobaan $i/5 menunggu tunnel VPN stabil..."
  sleep 3
done

if [[ "$PING_OK" == true ]]; then
  echo "[OK] Terhubung ke Server Pusat ($TARGET_IP)."
else
  echo "[GAGAL] Server Pusat ($TARGET_IP) tidak merespons setelah 5 percobaan."
  exit 1
fi

# --- 5. Uji Koneksi ke DVR/NVR Lokal (Opsional) ---
if [[ -n "$DVR_IP" ]]; then
  echo -e "\n=== Uji Koneksi ke DVR/NVR Lokal ($DVR_IP:$RTSP_PORT) ==="
  if ping -c 2 -W 2 "$DVR_IP" >/dev/null 2>&1; then
    echo "[OK] IP Lokal DVR ($DVR_IP) terjangkau."
    if timeout 3 bash -c "</dev/tcp/$DVR_IP/$RTSP_PORT" 2>/dev/null; then
      echo "[OK] Port RTSP ($RTSP_PORT) pada DVR terbuka dan siap digunakan."
    else
      echo "[PERINGATAN] IP DVR merespons ping, tetapi port RTSP $RTSP_PORT tertutup/terblokir."
    fi
  else
    echo "[PERINGATAN] IP Lokal DVR ($DVR_IP) tidak terjangkau. Cek kabel LAN & segmen IP."
  fi
fi

# --- 6. Pemasangan Systemd Watchdog Auto-Reconnect (Per 2 Menit) ---
if [[ "$SKIP_WATCHDOG" == false ]]; then
  echo -e "\n=== Memasang BGN Watchdog Auto-Reconnect (Systemd Timer) ==="

  cat <<EOF > "$WATCHDOG_SCRIPT"
#!/usr/bin/env bash
TARGET_INET="8.8.8.8"
BGN_CENTER="$TARGET_IP"
NVR_IP="$DVR_IP"
LOG_FILE="$WATCHDOG_LOG"

# Batasi ukuran log agar tidak memenuhi SSD (simpan 1000 baris terakhir jika > 5MB)
if [[ -f "\$LOG_FILE" ]] && [[ \$(stat -c%s "\$LOG_FILE") -gt 5242880 ]]; then
  tail -n 1000 "\$LOG_FILE" > "\${LOG_FILE}.tmp" && mv "\${LOG_FILE}.tmp" "\$LOG_FILE"
fi

# 1. Cek koneksi internet dasar
if ! ping -c 3 -W 3 "\$TARGET_INET" >/dev/null 2>&1; then
  echo "\$(date '+%Y-%m-%d %H:%M:%S') [WARN] Internet terputus, memuat ulang jaringan..." >> "\$LOG_FILE"
  if command -v netplan >/dev/null 2>&1 && compgen -G "/etc/netplan/*.yaml" >/dev/null; then
    netplan apply >/dev/null 2>&1 || true
  fi
  sleep 5
fi

# 2. Cek status layanan Tailscale
if ! systemctl is-active --quiet tailscaled; then
  echo "\$(date '+%Y-%m-%d %H:%M:%S') [WARN] tailscaled mati, menyalakan ulang..." >> "\$LOG_FILE"
  systemctl restart tailscaled
  sleep 5
fi

# 3. Cek konektivitas ke Server Pusat BGN via VPN
if ! ping -c 2 -W 2 "\$BGN_CENTER" >/dev/null 2>&1; then
  echo "\$(date '+%Y-%m-%d %H:%M:%S') [WARN] Ping ke BGN Pusat (\$BGN_CENTER) gagal." >> "\$LOG_FILE"
fi

# 4. Cek konektivitas lokal ke NVR (jika IP diisi)
if [[ -n "\$NVR_IP" ]] && ! ping -c 2 -W 2 "\$NVR_IP" >/dev/null 2>&1; then
  echo "\$(date '+%Y-%m-%d %H:%M:%S') [WARN] NVR lokal (\$NVR_IP) tidak merespons!" >> "\$LOG_FILE"
fi
EOF
  chmod +x "$WATCHDOG_SCRIPT"

  cat <<EOF > /etc/systemd/system/bgn-watchdog.service
[Unit]
Description=BGN SPPG CCTV Gateway Watchdog Service
After=network-online.target tailscaled.service

[Service]
Type=oneshot
ExecStart=$WATCHDOG_SCRIPT
EOF

  cat <<EOF > /etc/systemd/system/bgn-watchdog.timer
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
  systemctl enable --now bgn-watchdog.timer
  echo "[OK] Watchdog aktif (berjalan otomatis setiap 2 menit). Log: $WATCHDOG_LOG"
else
  echo -e "\n[*] Pemasangan watchdog dilewati (--skip-watchdog)."
fi

echo -e "\n[SELESAI] Deployment selesai. Log lengkap tersimpan di $LOG_FILE"