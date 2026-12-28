#!/usr/bin/env bash
set -euo pipefail

IFACE="${1:-}"
BACKUP_DIR="/var/backups/netplan-sppg"

if [[ "${EUID}" -ne 0 ]]; then
  echo "[!] Jalankan dengan sudo: sudo bash $0 [interface]"
  exit 1
fi

pick_iface() {
  if [[ -n "${IFACE}" ]]; then
    return
  fi
  IFACE="$(ip -br link show | awk -F: '$1 !~ /^(lo|tailscale|docker|veth|br-|virbr)/ {gsub(/^[ \t]+|[ \t]+$/,"",$1); print $1; exit}')"
  if [[ -z "${IFACE}" ]]; then
    echo "[!] Interface tidak terdeteksi. Contoh: sudo bash $0 enp1s0"
    exit 1
  fi
}

detect_ip_mode() {
  local iface="$1"
  local dynamic_ips static_ips yaml_dhcp yaml_static has_lease

  dynamic_ips="$(ip -4 -o addr show dev "${iface}" 2>/dev/null | awk '$0 ~ / dynamic / {print $4}' | paste -sd ', ' -)"
  static_ips="$(ip -4 -o addr show dev "${iface}" 2>/dev/null | awk '$0 !~ / dynamic / {print $4}' | paste -sd ', ' -)"

  has_lease="no"
  if ls /run/systemd/netif/leases/* 2>/dev/null | grep -qE "($(ip -o link show dev "${iface}" 2>/dev/null | awk '{print $2}' | tr -d ':'))" || \
     pgrep -af "dhclient.*${iface}|dhcpcd.*${iface}" >/dev/null 2>&1; then
    has_lease="yes"
  fi

  yaml_dhcp="no"
  yaml_static="no"
  if compgen -G "/etc/netplan/*.yaml" >/dev/null; then
    if grep -Ezo "(ethernets|wifis):[[:space:]]*[\r\n]+([[:space:]]+.*[\r\n]+)*[[:space:]]+${iface}:[[:space:]]*[\r\n]+([[:space:]]+.*[\r\n]+)*[[:space:]]+dhcp4:[[:space:]]*true" /etc/netplan/*.yaml 2>/dev/null | grep -q .; then
      yaml_dhcp="yes"
    fi
    if awk -v iface="${iface}" '
      $0 ~ "^[[:space:]]*" iface ":[[:space:]]*$" { in_iface=1; next }
      in_iface && $0 ~ "^[[:space:]]*[a-zA-Z0-9_-]+:[[:space:]]*$" && $0 !~ "^[[:space:]]+(addresses|dhcp4|routes|nameservers|access-points|gateway4|optional|mtu):" { in_iface=0 }
      in_iface && $0 ~ /addresses:/ { found=1 }
      END { exit (found ? 0 : 1) }
    ' /etc/netplan/*.yaml 2>/dev/null; then
      yaml_static="yes"
    fi
  fi

  local mode="NONE/DOWN"
  if [[ -n "${dynamic_ips}" && -n "${static_ips}" ]]; then
    mode="HYBRID (DHCP + STATIC)"
  elif [[ -n "${dynamic_ips}" ]]; then
    mode="DHCP"
  elif [[ -n "${static_ips}" ]]; then
    mode="STATIC"
  elif [[ "${yaml_dhcp}" == "yes" ]]; then
    mode="DHCP (konfigurasi saja, belum dapat IP)"
  elif [[ "${yaml_static}" == "yes" ]]; then
    mode="STATIC (konfigurasi saja, belum dapat IP)"
  fi

  echo "Interface        : ${iface}"
  echo "Mode Terdeteksi  : ${mode}"
  echo "IP Dynamic (DHCP): ${dynamic_ips:-none}"
  echo "IP Static        : ${static_ips:-none}"
  echo "Lease/Client Akt : ${has_lease}"
  echo "Netplan DHCP/Stat: ${yaml_dhcp}/${yaml_static}"
}

backup_netplan() {
  mkdir -p "${BACKUP_DIR}"
  local stamp
  stamp="$(date +%Y%m%d-%H%M%S)"
  if compgen -G "/etc/netplan/*.yaml" >/dev/null; then
    cp -a /etc/netplan/*.yaml "${BACKUP_DIR}/"
    tar -czf "${BACKUP_DIR}/netplan-${stamp}.tar.gz" -C /etc/netplan . 2>/dev/null || true
    echo "[OK] Backup tersimpan di ${BACKUP_DIR}/netplan-${stamp}.tar.gz"
  fi
}

apply_static_multi_ip() {
  local iface="$1"
  read -r -p "Masukkan daftar IPv4/CIDR (pisah koma, contoh 192.168.100.82/24,192.168.100.83/24): " IPS_RAW
  read -r -p "Gateway IPv4 (kosongkan jika tidak perlu): " GW
  read -r -p "DNS (pisah koma, contoh 1.1.1.1,8.8.8.8): " DNS_RAW

  local out_file="/etc/netplan/90-ganti-ip-${iface}.yaml"
  {
    echo "network:"
    echo "  version: 2"
    echo "  ethernets:"
    echo "    ${iface}:"
    echo "      dhcp4: false"
    echo "      addresses:"
    echo "${IPS_RAW}" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF{printf "        - %s\n", $0}'
    if [[ -n "${GW}" ]]; then
      echo "      routes:"
      echo "        - to: default"
      echo "          via: ${GW}"
    fi
    if [[ -n "${DNS_RAW}" ]]; then
      echo "      nameservers:"
      echo "        addresses:"
      echo "${DNS_RAW}" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | awk 'NF{printf "          - %s\n", $0}'
    fi
  } > "${out_file}"
  chmod 600 "${out_file}"
  netplan try --timeout 20 || netplan apply
}

apply_dhcp() {
  local iface="$1"
  local out_file="/etc/netplan/90-ganti-ip-${iface}.yaml"
  cat > "${out_file}" <<EOF
network:
  version: 2
  ethernets:
    ${iface}:
      dhcp4: true
EOF
  chmod 600 "${out_file}"
  netplan try --timeout 20 || netplan apply
}

pick_iface
echo "=== Deteksi Mode IP Saat Ini ==="
detect_ip_mode "${IFACE}"
echo ""

echo "Pilih tindakan:"
echo "  [1] Ubah ke STATIC (mendukung multi-IP)"
echo "  [2] Ubah ke DHCP"
echo "  [3] Keluar (hanya cek)"
read -r -p "Pilihan (1/2/3): " CHOICE

case "${CHOICE}" in
  1)
    backup_netplan
    apply_static_multi_ip "${IFACE}"
    echo "=== Status Setelah Perubahan ==="
    detect_ip_mode "${IFACE}"
    ;;
  2)
    backup_netplan
    apply_dhcp "${IFACE}"
    echo "=== Status Setelah Perubahan ==="
    detect_ip_mode "${IFACE}"
    ;;
  *)
    echo "Tidak ada perubahan."
    ;;
esac