#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR="/var/backups/netplan-sppg"
LOG_FILE="/var/log/ganti-ip.log"
IFACE=""
MODE="try"                # try | apply | dry
CONFIRM_TIMEOUT=30

die() { echo "[!] $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Jalankan dengan sudo: sudo bash $0 [interface]"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --try)     MODE="try";   shift ;;
    --apply)   MODE="apply"; shift ;;
    --dry-run) MODE="dry";   shift ;;
    -h|--help)
      cat <<EOF
Penggunaan: sudo $0 [interface] [--try|--apply|--dry-run]

  --try       Default. netplan try + auto-revert bila tidak dikonfirmasi.
  --apply     Langsung netplan apply (auto-apply; hati-hati di SSH).
  --dry-run   Validasi + tampilkan YAML, tidak menerapkan.
EOF
      exit 0 ;;
    -*) die "Flag tidak dikenal: $1" ;;
    *)  IFACE="$1"; shift ;;
  esac
done

# --- Logging (600) ---
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

# --- Validators ---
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

normalize_iface() { echo "${1%%@*}"; }

# --- Pick iface ---
pick_iface() {
  if [[ -n "$IFACE" ]]; then
    IFACE="$(normalize_iface "$IFACE")"
    ip link show dev "$IFACE" >/dev/null 2>&1 || die "Interface tidak ada: $IFACE"
    return
  fi
  IFACE="$(ip -br link show | awk -F'[[:space:]]+' '
    $1 ~ /^(lo|tailscale|docker|veth[0-9]|br-|br[0-9]|virbr|wg[0-9]|tun|tap)/ { next }
    $1 ~ /@/ { sub(/@.*/, "", $1) }
    $2 == "UP" { print $1; exit }
  ')"
  if [[ -z "$IFACE" ]]; then
    IFACE="$(ip -br link show | awk -F'[[:space:]]+' '
      $1 ~ /^(lo|tailscale|docker|veth|br-|virbr|wg|tun|tap)/ { next }
      $1 ~ /@/ { sub(/@.*/, "", $1) }
      NF { print $1; exit }
    ')"
  fi
  [[ -n "$IFACE" ]] || die "Interface tidak terdeteksi. Contoh: sudo bash $0 enp1s0"
}

# --- Deteksi status IP ---
detect_ip_mode() {
  local iface="$1"
  local dynamic_ips static_ips has_lease ifindex yaml_dhcp=0 yaml_static=0

  dynamic_ips="$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '$0 ~ / dynamic / {print $4}' | paste -sd ', ' -)"
  static_ips="$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '$0 !~ / dynamic / {print $4}' | paste -sd ', ' -)"

  # Perbaikan bug: lease systemd-netif dinamai by ifindex
  has_lease="no"
  ifindex="$(ip -o link show dev "$iface" 2>/dev/null | awk -F': ' '{print $1}' | tr -d ' ')"
  if [[ -n "$ifindex" && -f "/run/systemd/netif/leases/${ifindex}" ]]; then
    has_lease="yes"
  elif pgrep -f "dhclient.*${iface}" >/dev/null 2>&1 \
       || pgrep -f "dhcpcd.*${iface}" >/dev/null 2>&1; then
    has_lease="yes"
  fi

  # Parse YAML via awk (menggantikan grep -Ezo yang rapuh)
  if compgen -G "/etc/netplan/*.yaml" >/dev/null; then
    read -r yaml_dhcp yaml_static < <(awk -v iface="$iface" '
      BEGIN { in_section=0; in_iface=0; base=0; dhcp=0; stat=0 }
      /^[a-zA-Z]/ { in_section=0 }
      /^[[:space:]]*(ethernets|wifis):[[:space:]]*$/ { in_section=1; next }
      in_section && $0 ~ "^[[:space:]]+" iface ":[[:space:]]*$" {
        in_iface=1; base=match($0,/[^ ]/); next
      }
      in_iface {
        cur=match($0,/[^ ]/)
        if (cur <= base && $0 ~ /^[[:space:]]*[a-zA-Z0-9_-]+:/) { in_iface=0; next }
        if ($0 ~ /dhcp4:[[:space:]]*true/) dhcp=1
        if ($0 ~ /^[[:space:]]+addresses:/) stat=1
      }
      END { print dhcp+0, stat+0 }
    ' /etc/netplan/*.yaml) || true
  fi

  local mode="NONE/DOWN"
  if   [[ -n "$dynamic_ips" && -n "$static_ips" ]]; then mode="HYBRID (DHCP + STATIC)"
  elif [[ -n "$dynamic_ips" ]]; then mode="DHCP"
  elif [[ -n "$static_ips" ]]; then mode="STATIC"
  elif [[ "$yaml_dhcp" == "1" ]]; then mode="DHCP (konfigurasi saja, belum dapat IP)"
  elif [[ "$yaml_static" == "1" ]]; then mode="STATIC (konfigurasi saja, belum dapat IP)"
  fi

  echo "Interface        : $iface"
  echo "Mode Terdeteksi  : $mode"
  echo "IP Dynamic (DHCP): ${dynamic_ips:-none}"
  echo "IP Static        : ${static_ips:-none}"
  echo "Lease/Client Akt : $has_lease"
  echo "Netplan DHCP/Stat: $yaml_dhcp/$yaml_static"
}

# --- Backup timestamped folder (tidak saling timpa) ---
backup_netplan() {
  mkdir -p "$BACKUP_DIR"
  local stamp dir
  stamp="$(date +%Y%m%d-%H%M%S)"
  dir="${BACKUP_DIR}/${stamp}"
  mkdir -p "$dir"
  if compgen -G "/etc/netplan/*.yaml" >/dev/null; then
    cp -a /etc/netplan/*.yaml "$dir/"
    tar -czf "${BACKUP_DIR}/netplan-${stamp}.tar.gz" -C /etc/netplan . 2>/dev/null || true
    echo "[OK] Backup: $dir dan ${BACKUP_DIR}/netplan-${stamp}.tar.gz"
  fi
}

# --- Peringatkan file netplan lain yang mendefinisikan interface sama ---
warn_conflicting_files() {
  local iface="$1" out_file="$2" others
  others=$(grep -lE "^[[:space:]]+${iface}:[[:space:]]*$" /etc/netplan/*.yaml 2>/dev/null \
           | grep -vxF "$out_file" || true)
  if [[ -n "$others" ]]; then
    echo "[!] Peringatan: interface $iface juga didefinisikan di file lain:"
    echo "$others" | sed 's/^/      /'
    echo "    File ini (90-*) akan menimpa karena nomor lebih tinggi."
    echo "    Jika ragu, konsolidasikan ke satu file."
  fi
}

# --- Terapkan config netplan ---
apply_netplan() {
  local out_file="$1"
  netplan generate >/dev/null 2>&1 \
    || { echo "[!] netplan generate gagal; periksa $out_file"; return 1; }

  case "$MODE" in
    dry)
      echo "[DRY-RUN] Validasi OK. Perubahan TIDAK diterapkan."
      echo "[DRY-RUN] Isi $out_file:"
      cat "$out_file"
      ;;
    apply)
      netplan apply
      echo "[OK] netplan apply selesai."
      ;;
    try)
      echo "[*] netplan try (auto-revert dalam ${CONFIRM_TIMEOUT}s jika tidak dikonfirmasi)."
      echo "[*] Tekan ENTER dalam ${CONFIRM_TIMEOUT} detik untuk KONFIRMASI."
      if netplan try --help 2>&1 | grep -q -- '--timeout'; then
        netplan try --timeout "$CONFIRM_TIMEOUT" || { echo "[!] Di-revert."; return 1; }
      else
        netplan try || { echo "[!] Di-revert."; return 1; }
      fi
      ;;
  esac
}

# --- Static multi-IP ---
apply_static_multi_ip() {
  local iface="$1"
  local IPS_RAW="" GW="" DNS_RAW=""
  read -r -p "Daftar IPv4/CIDR (pisah koma, mis. 192.168.100.82/24,192.168.100.83/24): " IPS_RAW || true
  read -r -p "Gateway IPv4 (kosongkan jika tidak perlu): " GW || true
  read -r -p "DNS (pisah koma, mis. 1.1.1.1,8.8.8.8): " DNS_RAW || true

  [[ -n "${IPS_RAW// /}" ]] || { echo "[!] Daftar IP kosong."; return 1; }

  local raw_list=() e clean=()
  IFS=',' read -ra raw_list <<< "$IPS_RAW"
  for e in "${raw_list[@]}"; do
    e="$(echo "$e" | tr -d '[:space:]')"
    [[ -z "$e" ]] && continue
    validate_cidr "$e" || { echo "[!] CIDR tidak valid: $e"; return 1; }
    clean+=("$e")
  done
  (( ${#clean[@]} > 0 )) || { echo "[!] Tidak ada IP valid."; return 1; }

  if [[ -n "$GW" ]]; then
    GW="$(echo "$GW" | tr -d '[:space:]')"
    validate_ipv4 "$GW" || { echo "[!] Gateway tidak valid: $GW"; return 1; }
  fi

  local dns_clean=() d
  if [[ -n "$DNS_RAW" ]]; then
    IFS=',' read -ra raw_list <<< "$DNS_RAW"
    for d in "${raw_list[@]}"; do
      d="$(echo "$d" | tr -d '[:space:]')"
      [[ -z "$d" ]] && continue
      validate_ipv4 "$d" || { echo "[!] DNS tidak valid: $d"; return 1; }
      dns_clean+=("$d")
    done
  fi

  local out_file="/etc/netplan/90-ganti-ip-${iface}.yaml"
  warn_conflicting_files "$iface" "$out_file"

  {
    echo "network:"
    echo "  version: 2"
    echo "  ethernets:"
    echo "    ${iface}:"
    echo "      dhcp4: false"
    echo "      addresses:"
    for e in "${clean[@]}"; do echo "        - ${e}"; done
    if [[ -n "$GW" ]]; then
      echo "      routes:"
      echo "        - to: default"
      echo "          via: ${GW}"
    fi
    if (( ${#dns_clean[@]} > 0 )); then
      echo "      nameservers:"
      echo "        addresses:"
      for d in "${dns_clean[@]}"; do echo "          - ${d}"; done
    fi
  } > "$out_file"
  chmod 600 "$out_file"

  apply_netplan "$out_file"
}

# --- DHCP ---
apply_dhcp() {
  local iface="$1"
  local out_file="/etc/netplan/90-ganti-ip-${iface}.yaml"
  warn_conflicting_files "$iface" "$out_file"
  cat > "$out_file" <<EOF
network:
  version: 2
  ethernets:
    ${iface}:
      dhcp4: true
EOF
  chmod 600 "$out_file"
  apply_netplan "$out_file"
}

# --- Main ---
pick_iface
echo "=== Deteksi Mode IP Saat Ini ==="
detect_ip_mode "$IFACE"
echo "Mode apply: $MODE"
echo ""

echo "Pilih tindakan:"
echo "  [1] Ubah ke STATIC (mendukung multi-IP)"
echo "  [2] Ubah ke DHCP"
echo "  [3] Keluar (hanya cek)"
read -r -p "Pilihan (1/2/3): " CHOICE || true

case "$CHOICE" in
  1) backup_netplan; apply_static_multi_ip "$IFACE"; echo "=== Status Setelah Perubahan ==="; detect_ip_mode "$IFACE" ;;
  2) backup_netplan; apply_dhcp "$IFACE";            echo "=== Status Setelah Perubahan ==="; detect_ip_mode "$IFACE" ;;
  *) echo "Tidak ada perubahan." ;;
esac