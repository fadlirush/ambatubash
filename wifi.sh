#!/usr/bin/env bash
set -euo pipefail
umask 077

# ============================================================
# wifi-headless-connectv2.sh (fixed)
# Koneksi Wi-Fi headless via NetworkManager atau netplan/networkd
# ============================================================

BACKUP_DIR="/var/backups/netplan-sppg"
LOG_FILE="/var/log/wifi-headless-connect.log"
LOCK_FILE="/var/lock/wifi-headless-connect.lock"

die()  { echo "[!] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }

# ---------- Argumen ----------
IFACE="${1:-}"
HIDDEN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --hidden) HIDDEN=1; shift ;;
    --)       shift; break ;;
    -*)       die "Opsi tidak dikenal: $1" ;;
    *)        [[ -z "$IFACE" ]] && IFACE="$1"; shift ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Jalankan dengan sudo: sudo bash $0 [interface] [--hidden]"

# ---------- Lock ----------
mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -n 9 || die "Proses lain sedang berjalan (lock: $LOCK_FILE)"

# ---------- Log ----------
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
if (( $(stat -c%s "$LOG_FILE") > 5242880 )); then
  tail -n 1000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
fi
exec > >(tee -a "$LOG_FILE") 2>&1

# ---------- Validators ----------
validate_ipv4() {
  local ip="$1" o1 o2 o3 o4 o
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r o1 o2 o3 o4 <<< "$ip"
  for o in "$o1" "$o2" "$o3" "$o4"; do
    (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
  done
}

validate_cidr() {
  local cidr="$1" ip prefix
  [[ "$cidr" == */* ]] || return 1
  ip="${cidr%/*}"; prefix="${cidr#*/}"
  [[ "$prefix" =~ ^[0-9]+$ ]] && (( 10#$prefix >= 0 && 10#$prefix <= 32 )) || return 1
  validate_ipv4 "$ip"
}

# ---------- Pilih interface ----------
if [[ -z "${IFACE}" ]]; then
  IFACE="$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2; exit}')"
fi
if [[ -z "${IFACE}" ]]; then
  IFACE="$(ls /sys/class/net 2>/dev/null | awk '/^wl/{print; exit}')"
fi
if [[ -z "${IFACE}" || ! -d "/sys/class/net/${IFACE}" ]]; then
  die "Interface Wi-Fi tidak ditemukan."
fi

mkdir -p "${BACKUP_DIR}"

# ---------- Helper nmcli ----------
has_nm() {
  command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null
}

# Sanitasi nama koneksi dari SSID (hindari ':' yang merusak nmcli -t)
safe_con_name() {
  local ssid="$1" s h
  s="$(printf '%s' "$ssid" | tr -c 'a-zA-Z0-9._-' '_' | cut -c1-40)"
  h="$(printf '%s' "$ssid" | sha256sum | cut -c1-8)"
  printf 'sppg-wifi-%s-%s' "$s" "$h"
}

# Daftar semua profil wifi (bukan hanya yang aktif)
all_wifi_profiles() {
  nmcli -t -f NAME,TYPE con show 2>/dev/null \
    | awk -F: '$2=="wifi" || $2=="802-11-wireless" {print $1}'
}

# ---------- Tampilan status ----------
show_current_wifi() {
  local cur_ssid="" cur_ip="" cur_state="DISCONNECTED"
  cur_ip="$(ip -4 -o addr show dev "${IFACE}" 2>/dev/null | awk '{print $4}' | paste -sd ', ' -)"

  if has_nm; then
    cur_ssid="$(nmcli -g GENERAL.CONNECTION device show "$IFACE" 2>/dev/null | head -n1 || true)"
    [[ "$cur_ssid" == "--" ]] && cur_ssid=""
    cur_state="$(nmcli -t -f device,state dev status 2>/dev/null | awk -F: -v dev="$IFACE" '$1==dev {print $2; exit}')"
  elif command -v iwgetid >/dev/null 2>&1; then
    cur_ssid="$(iwgetid -r "$IFACE" 2>/dev/null || true)"
  elif command -v wpa_cli >/dev/null 2>&1; then
    cur_ssid="$(wpa_cli -i "$IFACE" status 2>/dev/null | awk -F= '/^ssid=/{print $2; exit}' || true)"
  fi

  echo "=== Status Wi-Fi Saat Ini ==="
  echo "Interface : $IFACE"
  echo "State     : ${cur_state:-UNKNOWN}"
  echo "SSID Aktif: ${cur_ssid:-<tidak terhubung>}"
  echo "IPv4      : ${cur_ip:-<belum ada IP>}"
}

# ---------- Karantina netplan konflik ----------
quarantine_conflicting_netplan() {
  local stamp moved=0 f base
  stamp="$(date +%Y%m%d-%H%M%S)"
  mkdir -p "${BACKUP_DIR}/conflict-${stamp}"

  shopt -s nullglob
  for f in /etc/netplan/*.yaml; do
    base="$(basename "$f")"
    # Lewati file export NM bila backend NM
    has_nm && [[ "$base" == 90-NM-*.yaml ]] && continue

    # Match nama interface yang di-escape agar '.' tidak jadi wildcard
    if grep -qE "(^|[[:space:]])${IFACE//./\\.}:|name:[[:space:]]*\"?${IFACE//./\\.}\"?" "$f" 2>/dev/null; then
      if grep -qE "ethernets:|renderer:[[:space:]]*networkd" "$f" 2>/dev/null \
         || [[ "$base" == "99-wifi-sppg.yaml" ]]; then
        mv "$f" "${BACKUP_DIR}/conflict-${stamp}/"
        info "Memindahkan konflik netplan: $base -> ${BACKUP_DIR}/conflict-${stamp}/"
        moved=1
      fi
    fi
  done
  shopt -u nullglob

  (( moved )) && info "Backup konflik: ${BACKUP_DIR}/conflict-${stamp}/"
}

# ---------- YAML escape (aman untuk double-quoted YAML) ----------
escape_yaml() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# ---------- Diagnosa ----------
diagnose_wifi_failure() {
  local ssid="$1"
  local log_snippet=""

  if command -v journalctl >/dev/null 2>&1; then
    log_snippet="$(journalctl -u NetworkManager -u wpa_supplicant -u systemd-networkd \
      --since "60 seconds ago" --no-pager 2>/dev/null | tail -n 60 || true)"
  fi

  echo ""
  echo "=== Diagnosa Kegagalan Wi-Fi (${ssid}) ==="

  if command -v rfkill >/dev/null 2>&1 && rfkill list wifi 2>/dev/null | grep -qiE "blocked: yes|hard blocked: yes"; then
    echo "[ERROR: RFKILL] Wi-Fi terblokir. Coba: rfkill unblock wifi"
    return
  fi

  if echo "$log_snippet" | grep -qiE "4-way handshake|reason=15|secrets were required|no secrets|wrong key|auth.*failed|deauthenticat.*ieee80211_reason=2|4way"; then
    echo "[ERROR: KEMUNGKINAN PASSWORD SALAH / AUTH GAGAL]"
    echo "  Cek password, tipe keamanan (WPA2/WPA3-SAE), atau MAC filtering di router."
    return
  fi

  if echo "$log_snippet" | grep -qiE "ssid.*not found|no network|association.*timeout|scan.*fail"; then
    echo "[ERROR: SSID / SINYAL] AP '${ssid}' tidak merespons atau sinyal terlalu lemah."
    return
  fi

  if echo "$log_snippet" | grep -qiE "dhcp.*timeout|ip-config|no lease|dhcp4.*fail"; then
    echo "[ERROR: DHCP / IP GAGAL] Terhubung ke AP, tapi tidak dapat IPv4. Coba mode Static."
    return
  fi

  if echo "$log_snippet" | grep -qiE "invalid yaml|failed to generate"; then
    echo "[ERROR: YAML NETPLAN INVALID] Jalankan: sudo netplan generate"
    return
  fi

  echo "[ERROR: UMUM] Cuplikan log terakhir:"
  if [[ -n "$log_snippet" ]]; then
    echo "$log_snippet" | tail -n 15
  else
    echo "  (journalctl tidak tersedia; cek /var/log/syslog atau dmesg | tail -n 20)"
  fi
}

# ---------- Nonaktifkan autoconnect profil wifi lama ----------
disable_other_autoconnect() {
  local new_conn="$1" old
  while IFS= read -r old; do
    [[ -z "$old" || "$old" == "$new_conn" ]] && continue
    nmcli con modify "$old" connection.autoconnect no 2>/dev/null || true
    info "Menonaktifkan autoconnect profil lama: $old"
  done < <(all_wifi_profiles)
}

# ---------- Koneksi via NetworkManager ----------
connect_via_nm() {
  local ssid="$1" psk="$2" mode="$3" static_ip="$4" gw="$5" dns_raw="$6"
  local con_name out

  con_name="$(safe_con_name "$ssid")"
  info "Nama profil NM: $con_name"

  # Hapus profil lama dengan nama sama agar kredensial tidak bentrok
  if nmcli -g NAME con show 2>/dev/null | grep -qxF "$con_name"; then
    nmcli con delete "$con_name" >/dev/null 2>&1 || true
    info "Menghapus profil lama: $con_name"
  fi

  nmcli dev wifi rescan ifname "$IFACE" 2>/dev/null || true
  sleep 2

  local hidden_args=()
  (( HIDDEN )) && hidden_args=(hidden yes)

  if [[ "$mode" == "2" ]]; then
    # Mode STATIC: buat profil dulu, baru up (hindari DHCP sementara)
    local dns_nm
    dns_nm="$(echo "$dns_raw" | tr ',' ' ' | xargs || true)"

    if ! out=$(nmcli con add type wifi con-name "$con_name" ifname "$IFACE" \
              ssid "$ssid" 2>&1); then
      echo "$out"
      diagnose_wifi_failure "$ssid"
      return 1
    fi

    if [[ -n "$psk" ]]; then
      nmcli con modify "$con_name" wifi-sec.key-mgmt wpa-psk 2>/dev/null || true
      # Password dikirim via stdin (--) agar tidak tampil di ps
      if ! out=$(printf '%s' "$psk" | nmcli --ask con modify "$con_name" wifi-sec.psk 2>&1); then
        echo "$out"
        nmcli con delete "$con_name" >/dev/null 2>&1 || true
        diagnose_wifi_failure "$ssid"
        return 1
      fi
    fi

    nmcli con modify "$con_name" ipv4.method manual ipv4.addresses "$static_ip"
    [[ -n "$gw" ]]     && nmcli con modify "$con_name" ipv4.gateway "$gw"
    [[ -n "$dns_nm" ]] && nmcli con modify "$con_name" ipv4.dns "$dns_nm"

    if ! out=$(nmcli con up "$con_name" 2>&1); then
      echo "$out"
      diagnose_wifi_failure "$ssid"
      return 1
    fi
  else
    # Mode DHCP
    if [[ -n "$psk" ]]; then
      if ! out=$(nmcli dev wifi connect "$ssid" ifname "$IFACE" \
                name "$con_name" password "$psk" "${hidden_args[@]}" 2>&1); then
        echo "$out"
        diagnose_wifi_failure "$ssid"
        return 1
      fi
    else
      if ! out=$(nmcli dev wifi connect "$ssid" ifname "$IFACE" \
                name "$con_name" "${hidden_args[@]}" 2>&1); then
        echo "$out"
        diagnose_wifi_failure "$ssid"
        return 1
      fi
    fi
  fi

  disable_other_autoconnect "$con_name"
  ok "Terhubung via NetworkManager dengan profil: $con_name"
}

# ---------- Koneksi via Netplan/networkd ----------
connect_via_netplan() {
  local ssid="$1" psk="$2" mode="$3" static_ip="$4" gw="$5" dns_raw="$6"
  local netplan_file="/etc/netplan/99-wifi-sppg.yaml"
  local ssid_esc psk_esc

  quarantine_conflicting_netplan
  ssid_esc="$(escape_yaml "$ssid")"
  psk_esc="$(escape_yaml "$psk")"

  {
    echo "network:"
    echo "  version: 2"
    echo "  renderer: networkd"
    echo "  wifis:"
    echo "    ${IFACE}:"
    echo "      optional: true"
    if [[ "$mode" == "2" ]]; then
      echo "      dhcp4: false"
      echo "      addresses:"
      echo "        - ${static_ip}"
      if [[ -n "$gw" ]]; then
        echo "      routes:"
        echo "        - to: default"
        echo "          via: ${gw}"
      fi
      if [[ -n "$dns_raw" ]]; then
        echo "      nameservers:"
        echo "        addresses:"
        echo "$dns_raw" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF{printf "          - %s\n", $0}'
      fi
    else
      echo "      dhcp4: true"
    fi
    echo "      access-points:"
    echo "        \"${ssid_esc}\":"
    if [[ -n "$psk" ]]; then
      echo "          password: \"${psk_esc}\""
    fi
    (( HIDDEN )) && echo "          hidden: true"
  } > "$netplan_file"

  chmod 600 "$netplan_file"

  if ! netplan generate 2>/tmp/netplan-gen.err; then
    echo "[!] netplan generate gagal:"
    cat /tmp/netplan-gen.err
    diagnose_wifi_failure "$ssid"
    return 1
  fi

  if ! netplan try --help 2>&1 | grep -q -- '--timeout'; then
    info "netplan versi lama tanpa --timeout; pakai mode default."
    if ! netplan try; then
      diagnose_wifi_failure "$ssid"
      return 1
    fi
  else
    if ! netplan try --timeout 30; then
      echo "[!] netplan try gagal atau di-revert oleh user."
      diagnose_wifi_failure "$ssid"
      return 1
    fi
  fi

  ok "Terhubung via netplan/networkd."
}

# ---------- Main ----------
ip link set "$IFACE" up 2>/dev/null || true
show_current_wifi
echo ""

if command -v nmcli >/dev/null 2>&1 && has_nm; then
  nmcli dev wifi rescan ifname "$IFACE" 2>/dev/null || true
  sleep 2
  echo "=== Daftar SSID (NetworkManager) ==="
  nmcli -f IN-USE,SSID,SIGNAL,SECURITY dev wifi list ifname "$IFACE" 2>/dev/null || true
elif command -v iw >/dev/null 2>&1; then
  echo "=== Scan SSID pada ${IFACE} ==="
  iw dev "$IFACE" scan 2>/dev/null \
    | awk '/SSID:/{$1=""; sub(/^ /,""); if(length($0)) print " - " $0}' \
    | sort -u || true
fi

echo ""
read -r -p "Masukkan SSID Wi-Fi tujuan: " SSID || true
[[ -z "${SSID:-}" ]] && die "SSID tidak boleh kosong."

read -r -s -p "Masukkan Password Wi-Fi (kosongkan jika Open): " PSK || true
echo ""

echo "Mode IP: [1] DHCP (default)  [2] Static IP"
read -r -p "Pilih (1/2): " IP_MODE || true
IP_MODE="${IP_MODE:-1}"

STATIC_IP="" GATEWAY="" DNS_RAW=""
if [[ "$IP_MODE" == "2" ]]; then
  read -r -p "IPv4/CIDR (contoh 192.168.1.50/24): " STATIC_IP || true
  read -r -p "Gateway IPv4 (kosongkan jika tidak perlu): " GATEWAY || true
  read -r -p "DNS (pisah koma, contoh 1.1.1.1,8.8.8.8): " DNS_RAW || true

  validate_cidr "$STATIC_IP" || die "IPv4/CIDR tidak valid: $STATIC_IP"
  if [[ -n "$GATEWAY" ]]; then
    GATEWAY="$(echo "$GATEWAY" | tr -d '[:space:]')"
    validate_ipv4 "$GATEWAY" || die "Gateway tidak valid: $GATEWAY"
  fi
  if [[ -n "$DNS_RAW" ]]; then
    IFS=',' read -ra dns_arr <<< "$DNS_RAW"
    for d in "${dns_arr[@]}"; do
      d="$(echo "$d" | tr -d '[:space:]')"
      [[ -z "$d" ]] && continue
      validate_ipv4 "$d" || die "DNS tidak valid: $d"
    done
  fi
fi

RC=0
if has_nm; then
  info "Backend: NetworkManager (roaming dinamis)"
  connect_via_nm "$SSID" "$PSK" "$IP_MODE" "$STATIC_IP" "$GATEWAY" "$DNS_RAW" || RC=$?
else
  info "Backend: Headless Netplan/networkd"
  connect_via_netplan "$SSID" "$PSK" "$IP_MODE" "$STATIC_IP" "$GATEWAY" "$DNS_RAW" || RC=$?
fi

echo ""
show_current_wifi
echo "=== Uji Koneksi ==="
ping -c 2 -W 3 1.1.1.1 || true

exit "$RC"