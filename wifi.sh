#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "[!] Jalankan dengan sudo: sudo bash $0 [interface]"
  exit 1
fi

IFACE="${1:-}"
if [[ -z "${IFACE}" ]]; then
  IFACE="$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2; exit}')"
fi
if [[ -z "${IFACE}" ]]; then
  IFACE="$(ls /sys/class/net 2>/dev/null | awk '/^wl/{print; exit}')"
fi

if [[ -z "${IFACE}" || ! -d "/sys/class/net/${IFACE}" ]]; then
  echo "[!] Interface Wi-Fi tidak ditemukan."
  exit 1
fi

BACKUP_DIR="/var/backups/netplan-sppg"
mkdir -p "${BACKUP_DIR}"

has_nm() {
  command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null
}

show_current_wifi() {
  local cur_ssid="" cur_ip="" cur_state="DISCONNECTED"
  cur_ip="$(ip -4 -o addr show dev "${IFACE}" 2>/dev/null | awk '{print $4}' | paste -sd ', ' -)"

  if has_nm; then
    cur_ssid="$(nmcli -t -f active,device,ssid dev wifi 2>/dev/null | awk -F: -v dev="${IFACE}" '$1=="yes" && $2==dev {print $3; exit}')"
    cur_state="$(nmcli -t -f device,state dev status 2>/dev/null | awk -F: -v dev="${IFACE}" '$1==dev {print $2; exit}')"
  elif command -v iwgetid >/dev/null 2>&1; then
    cur_ssid="$(iwgetid -r "${IFACE}" 2>/dev/null || true)"
  elif command -v wpa_cli >/dev/null 2>&1; then
    cur_ssid="$(wpa_cli -i "${IFACE}" status 2>/dev/null | awk -F= '/^ssid=/{print $2; exit}' || true)"
  fi

  echo "=== Status Wi-Fi Saat Ini ==="
  echo "Interface : ${IFACE}"
  echo "State     : ${cur_state:-UNKNOWN}"
  echo "SSID Aktif: ${cur_ssid:-<tidak terhubung>}"
  echo "IPv4      : ${cur_ip:-<belum ada IP>}"
}

quarantine_conflicting_netplan() {
  local stamp moved=0
  stamp="$(date +%Y%m%d-%H%M%S)"
  mkdir -p "${BACKUP_DIR}/conflict-${stamp}"

  shopt -s nullglob
  for f in /etc/netplan/*.yaml; do
    # Lewati file hasil export NetworkManager (90-NM-*) bila backend memang NM
    if has_nm && [[ "$(basename "$f")" == 90-NM-*.yaml ]]; then
      continue
    fi
    if grep -qE "(^|[[:space:]])${IFACE}:|name:[[:space:]]*\"?${IFACE}\"?" "$f" 2>/dev/null; then
      if grep -qE "ethernets:|renderer:[[:space:]]*networkd" "$f" 2>/dev/null || [[ "$(basename "$f")" == "99-wifi-sppg.yaml" ]]; then
        mv "$f" "${BACKUP_DIR}/conflict-${stamp}/"
        echo "[*] Memindahkan konflik netplan: $(basename "$f") -> ${BACKUP_DIR}/conflict-${stamp}/"
        moved=1
      fi
    fi
  done
  shopt -u nullglob

  if [[ "${moved}" -eq 1 ]]; then
    echo "[*] Backup konflik tersimpan di ${BACKUP_DIR}/conflict-${stamp}/"
  fi
}

escape_yaml() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

connect_via_nm() {
  local ssid="$1" psk="$2" mode="$3" static_ip="$4" gw="$5" dns_raw="$6"
  local old_conns="" con_name="sppg-wifi-${ssid}"

  # Cegah profil lama rebutan auto-connect saat pindah SSID
  old_conns="$(nmcli -t -f NAME,TYPE,DEVICE con show --active 2>/dev/null | awk -F: -v dev="${IFACE}" '$2=="wifi" && $4==dev {print $1}')"

  nmcli dev wifi rescan ifname "${IFACE}" 2>/dev/null || true
  sleep 1

  # Hapus profil lama dengan nama sama agar tidak bentrok kredensial
  if nmcli -t -f NAME con show 2>/dev/null | grep -qx "${con_name}"; then
    nmcli con delete "${con_name}" >/dev/null 2>&1 || true
  fi

  if [[ -n "${psk}" ]]; then
    nmcli dev wifi connect "${ssid}" ifname "${IFACE}" name "${con_name}" password "${psk}"
  else
    nmcli dev wifi connect "${ssid}" ifname "${IFACE}" name "${con_name}"
  fi

  if [[ "${mode}" == "2" ]]; then
    local dns_nm
    dns_nm="$(echo "${dns_raw}" | tr ',' ' ' | xargs || true)"
    nmcli con modify "${con_name}" ipv4.method manual ipv4.addresses "${static_ip}"
    [[ -n "${gw}" ]] && nmcli con modify "${con_name}" ipv4.gateway "${gw}"
    [[ -n "${dns_nm}" ]] && nmcli con modify "${con_name}" ipv4.dns "${dns_nm}"
    nmcli con up "${con_name}"
  fi

  # Matikan autoconnect pada koneksi Wi-Fi aktif sebelumnya agar tidak balik lagi
  while IFS= read -r old; do
    [[ -z "${old}" || "${old}" == "${con_name}" ]] && continue
    nmcli con modify "${old}" connection.autoconnect no 2>/dev/null || true
  done <<< "${old_conns}"
}

diagnose_wifi_failure() {
  local ssid="$1"
  local log_snippet=""

  if command -v journalctl >/dev/null 2>&1; then
    log_snippet="$(journalctl -u NetworkManager -u wpa_supplicant -u systemd-networkd --since "45 seconds ago" --no-pager 2>/dev/null | tail -n 40 || true)"
  fi

  echo ""
  echo "=== Diagnosa Kegagalan Wi-Fi (${ssid}) ==="

  if command -v rfkill >/dev/null 2>&1 && rfkill list wifi 2>/dev/null | grep -qiE "blocked: yes|hard blocked: yes"; then
    echo "[ERROR: RFKILL] Wi-Fi terblokir hardware/software (cek 'rfkill unblock wifi')."
    return
  fi

  if echo "${log_snippet}" | grep -qiE "4-way handshake|reason=15|secrets were required|no secrets|wrong key|auth.*failed|deauthenticat.*ieee80211_reason=2|4way"; then
    echo "[ERROR: KEMUNGKINAN PASSWORD SALAH / AUTH GAGAL] Handshake WPA gagal atau kredensial ditolak AP."
    echo "  Saran: cek ulang password SSID '${ssid}', tipe keamanan (WPA2/WPA3), atau apakah MAC filtering aktif di router."
    return
  fi

  if echo "${log_snippet}" | grep -qiE "ssid.*not found|no network|association.*timeout|scan.*fail"; then
    echo "[ERROR: SSID / SINYAL] AP '${ssid}' tidak merespons atau sinyal terlalu lemah."
    return
  fi

  if echo "${log_snippet}" | grep -qiE "dhcp.*timeout|ip-config|no lease|dhcp4.*fail"; then
    echo "[ERROR: DHCP / IP GAGAL] Terhubung ke AP, tapi tidak mendapat IPv4 (coba mode Static IP atau cek DHCP server)."
    return
  fi

  if echo "${log_snippet}" | grep -qiE "changes device type|invalid yaml|failed to generate"; then
    echo "[ERROR: KONFLIK NETPLAN] Ada definisi interface/tipe ganda di /etc/netplan/."
    return
  fi

  echo "[ERROR: UMUM] Koneksi gagal tanpa pola spesifik. Cuplikan log terakhir:"
  if [[ -n "${log_snippet}" ]]; then
    echo "${log_snippet}" | tail -n 12
  else
    echo "  (journalctl tidak tersedia; cek /var/log/syslog atau dmesg | tail -n 20)"
  fi
}

connect_via_netplan() {
  local ssid="$1" psk="$2" mode="$3" static_ip="$4" gw="$5" dns_raw="$6"
  local netplan_file="/etc/netplan/99-wifi-sppg.yaml"
  local ssid_esc psk_esc

  quarantine_conflicting_netplan
  ssid_esc="$(escape_yaml "${ssid}")"
  psk_esc="$(escape_yaml "${psk}")"

  {
    echo "network:"
    echo "  version: 2"
    echo "  renderer: networkd"
    echo "  wifis:"
    echo "    ${IFACE}:"
    if [[ "${mode}" == "2" ]]; then
      echo "      dhcp4: false"
      echo "      addresses:"
      echo "        - ${static_ip}"
      if [[ -n "${gw}" ]]; then
        echo "      routes:"
        echo "        - to: default"
        echo "          via: ${gw}"
      fi
      if [[ -n "${dns_raw}" ]]; then
        echo "      nameservers:"
        echo "        addresses:"
        echo "${dns_raw}" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF{printf "          - %s\n", $0}'
      fi
    else
      echo "      dhcp4: true"
    fi
    echo "      access-points:"
    echo "        \"${ssid_esc}\":"
    if [[ -n "${psk}" ]]; then
      echo "          password: \"${psk_esc}\""
    fi
  } > "${netplan_file}"

  chmod 600 "${netplan_file}"
  netplan generate
  netplan try --timeout 20 || netplan apply
}

ip link set "${IFACE}" up 2>/dev/null || true
show_current_wifi
echo ""

if command -v nmcli >/dev/null 2>&1 && has_nm; then
  nmcli dev wifi rescan ifname "${IFACE}" 2>/dev/null || true
  echo "=== Daftar SSID (NetworkManager) ==="
  nmcli -f IN-USE,SSID,SIGNAL,SECURITY dev wifi list ifname "${IFACE}" 2>/dev/null || true
elif command -v iw >/dev/null 2>&1; then
  echo "=== Scan SSID pada ${IFACE} ==="
  iw dev "${IFACE}" scan 2>/dev/null | awk '/SSID:/{$1=""; sub(/^ /,""); if(length($0)) print " - " $0}' | sort -u || true
fi

echo ""
read -r -p "Masukkan SSID Wi-Fi tujuan: " SSID
[[ -z "${SSID}" ]] && { echo "[!] SSID tidak boleh kosong."; exit 1; }

read -r -s -p "Masukkan Password Wi-Fi (kosongkan jika Open): " PSK
echo ""

echo "Mode IP: [1] DHCP (default)  [2] Static IP"
read -r -p "Pilih (1/2): " IP_MODE
IP_MODE="${IP_MODE:-1}"

STATIC_IP="" GATEWAY="" DNS_RAW=""
if [[ "${IP_MODE}" == "2" ]]; then
  read -r -p "IPv4/CIDR (contoh 192.168.1.50/24): " STATIC_IP
  read -r -p "Gateway IPv4 (kosongkan jika tidak perlu): " GATEWAY
  read -r -p "DNS (pisah koma, contoh 1.1.1.1,8.8.8.8): " DNS_RAW
fi

if has_nm; then
  echo "[*] Backend terdeteksi: NetworkManager (roaming dinamis)."
  connect_via_nm "${SSID}" "${PSK}" "${IP_MODE}" "${STATIC_IP}" "${GATEWAY}" "${DNS_RAW}"
else
  echo "[*] Backend terdeteksi: Headless Netplan/networkd."
  connect_via_netplan "${SSID}" "${PSK}" "${IP_MODE}" "${STATIC_IP}" "${GATEWAY}" "${DNS_RAW}"
fi

echo ""
show_current_wifi
echo "=== Uji Koneksi ==="
ping -c 2 -W 3 1.1.1.1 || true
