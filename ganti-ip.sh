#!/usr/bin/env bash
set -euo pipefail
umask 077

# ============================================================
# ganti-ip-v3.1.sh
# Ganti konfigurasi IP (statik/DHCP) physical NIC Ethernet
# Aman untuk Linux Mint + k3s + Docker + Tailscale
# Interface picker: dialog / whiptail / pure-bash arrow / numbered
# ============================================================

BACKUP_DIR="/var/backups/ganti-ip"
LOG_FILE="/var/log/ganti-ip.log"
LOCK_FILE="/var/lock/ganti-ip.lock"

# ---------- Basic helpers ----------
die()  { echo "[!] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }
ok()   { echo "[OK] $*"; }
warn() { echo "[WARN] $*" >&2; }

require_val() {
  [[ -n "${2:-}" && "${2}" != -* ]] || die "Opsi $1 membutuhkan nilai"
}

usage() {
  cat <<'EOF'
Penggunaan: sudo ganti-ip-v3.1.sh [OPSI] [INTERFACE]

Aksi:
  (tanpa)          Mode interaktif penuh
  --status         Tampilkan status IP interface
  --list           Daftar physical NIC Ethernet yang eligible
  --reset          Hapus konfigurasi yang dibuat script ini

Mode IP:
  --static         Set IP statik (perlu --ips, opsional --gw dan --dns)
  --dhcp           Set DHCP

Argumen mode statik:
  --ips <CSV>      Daftar CIDR, mis. "192.168.1.50/24,192.168.1.51/24"
  --gw  <IP>       Gateway IPv4 (opsional)
  --dns <CSV>      DNS, mis. "1.1.1.1,8.8.8.8" (opsional)

Opsi umum:
  --menu           Paksa tampilkan menu pilihan interface meski hanya 1 NIC
  --auto           Auto-pick interface (non-interactive, untuk automation)
  --dry-run        Tampilkan rencana tanpa menerapkan
  -y, --yes        Jangan minta konfirmasi
  -h, --help       Bantuan ini

Contoh:
  sudo ganti-ip-v3.1.sh
  sudo ganti-ip-v3.1.sh enp1s0
  sudo ganti-ip-v3.1.sh enp1s0 --static --ips 192.168.1.50/24 --gw 192.168.1.1 --dns 1.1.1.1,8.8.8.8
  sudo ganti-ip-v3.1.sh enp1s0 --dhcp
  sudo ganti-ip-v3.1.sh --list
  sudo ganti-ip-v3.1.sh --auto --dhcp
EOF
}

# ---------- CLI state ----------
IFACE=""
ACTION="interactive"      # interactive | status | list | reset
IP_MODE=""                # static | dhcp (kosong = prompt)
IPS_ARG=""
GW_ARG=""
DNS_ARG=""
DRY_RUN=0
ASSUME_YES=0
FORCE_MENU=0
AUTO_PICK="${AUTO_PICK:-0}"

# ---------- Arg parsing ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --status)  ACTION="status"; shift ;;
    --list)    ACTION="list"; shift ;;
    --reset)   ACTION="reset"; shift ;;
    --static)  IP_MODE="static"; shift ;;
    --dhcp)    IP_MODE="dhcp"; shift ;;
    --ips)     require_val "$1" "${2:-}"; IPS_ARG="$2"; shift 2 ;;
    --gw)      require_val "$1" "${2:-}"; GW_ARG="$2"; shift 2 ;;
    --dns)     require_val "$1" "${2:-}"; DNS_ARG="$2"; shift 2 ;;
    --menu)    FORCE_MENU=1; shift ;;
    --auto)    AUTO_PICK=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -y|--yes)  ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --)        shift; break ;;
    -*)        die "Opsi tidak dikenal: $1" ;;
    *)         [[ -z "$IFACE" ]] && IFACE="$1"; shift ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Jalankan dengan sudo: sudo $0"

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

# ---------- Detection ----------
has_nm() {
  command -v nmcli >/dev/null 2>&1 \
    && systemctl is-active --quiet NetworkManager 2>/dev/null
}

has_networkd() {
  systemctl is-active --quiet systemd-networkd 2>/dev/null
}

nm_manages_iface() {
  local iface="$1"
  nmcli -t -f DEVICE,STATE device status 2>/dev/null \
    | awk -F: -v dev="$iface" '$1==dev && $2!="unmanaged" && $2!="" {found=1} END{exit !found}'
}

is_physical_interface() {
  local iface="$1"
  [[ -e "/sys/class/net/${iface}/device" ]] && return 0
  [[ -e "/sys/class/net/${iface}/phy80211" ]] && return 0
  return 1
}

interface_is_wifi() {
  local iface="$1"
  [[ -d "/sys/class/net/${iface}/wireless" ]] && return 0
  [[ -e "/sys/class/net/${iface}/phy80211" ]] && return 0
  [[ "$iface" == wl* || "$iface" == wlan* ]] && return 0
  return 1
}

normalize_iface() {
  echo "${1%%@*}"
}

# ---------- Interactive picker ----------
sanitize_label() {
  printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037\177' | cut -c1-60
}

# Pure-bash arrow picker. Menu → stderr, index → stdout.
pick_arrow() {
  local prompt="$1"; shift
  local -a items=("$@")
  local n=${#items[@]}
  (( n > 0 )) || return 1
  local sel=0 key rest lines=0 i

  tput civis >&2 2>/dev/null || true
  while true; do
    (( lines > 0 )) && printf '\033[%dA' "$lines" >&2
    printf '\033[2K%s\n' "$prompt" >&2
    for ((i=0; i<n; i++)); do
      if (( i == sel )); then
        printf '\033[2K\033[7m ▶ %s \033[0m\n' "${items[$i]}" >&2
      else
        printf '\033[2K   %s\n' "${items[$i]}" >&2
      fi
    done
    printf '\033[2K   [↑/↓ pilih, Enter konfirmasi, q batal]\n' >&2
    lines=$(( n + 2 ))

    IFS= read -rsn1 key || key=""
    case "$key" in
      $'\x1b')
        IFS= read -rsn2 -t 0.1 rest || rest=""
        case "$rest" in
          '[A') (( sel > 0 )) && (( sel-- )) || true ;;
          '[B') (( sel < n-1 )) && (( sel++ )) || true ;;
        esac
        ;;
      ''|$'\n'|$'\r') break ;;
      k) (( sel > 0 )) && (( sel-- )) || true ;;
      j) (( sel < n-1 )) && (( sel++ )) || true ;;
      q|Q)
        tput cnorm >&2 2>/dev/null || true
        printf '\033[%dA\033[J' "$lines" >&2
        return 1 ;;
    esac
  done
  tput cnorm >&2 2>/dev/null || true
  printf '\033[%dA\033[J' "$lines" >&2
  echo "$sel"
}

# Kandidat interface: physical NIC, non-Wi-Fi
# Output tab-separated: name, state, ipv4, mac
collect_eth_candidates() {
  local cand state ip mac
  while IFS= read -r cand; do
    [[ -z "$cand" ]] && continue
    is_physical_interface "$cand" || continue
    interface_is_wifi "$cand" && continue
    state=$(ip -br link show dev "$cand" 2>/dev/null | awk '{print $2}')
    ip=$(ip -4 -o addr show dev "$cand" 2>/dev/null | awk '{print $4}' | paste -sd ',' -)
    mac=$(cat "/sys/class/net/${cand}/address" 2>/dev/null || echo "?")
    printf '%s\t%s\t%s\t%s\n' "$cand" "${state:-?}" "${ip:-none}" "$mac"
  done < <(ip -br link show | awk -F'[[:space:]]+' '
    $1 ~ /@/ { sub(/@.*/, "", $1) }
    NF { print $1 }
  ')
}

# Set global IFACE. Return 0 jika berhasil.
pick_iface_interactive() {
  local -a raw=()
  mapfile -t raw < <(collect_eth_candidates)

  if (( ${#raw[@]} == 0 )); then
    die "Tidak ada physical NIC Ethernet terdeteksi.
       Cek kabel / driver, atau jalankan: ip -br link show"
  fi

  if (( ${#raw[@]} == 1 )) && [[ "$FORCE_MENU" != "1" ]]; then
    IFACE="$(cut -f1 <<< "${raw[0]}")"
    info "Hanya 1 interface eligible: $IFACE (gunakan --menu untuk memaksa menu)"
    return 0
  fi

  local -a names=() labels=()
  local line name state ip mac i
  for line in "${raw[@]}"; do
    IFS=$'\t' read -r name state ip mac <<< "$line"
    names+=("$name")
    labels+=("$(printf '%-12s  state=%-8s  ip=%-18s  mac=%s' \
              "$name" "$state" "${ip:-none}" "$mac")")
  done

  names+=("__MANUAL__")
  labels+=("(Ketik nama interface manual)")

  local choice="" picked=""

  # 1. dialog
  if command -v dialog >/dev/null 2>&1 && [[ -t 0 && -t 1 ]]; then
    local -a m=()
    for ((i=0; i<${#labels[@]}; i++)); do m+=("$i" "${labels[$i]}"); done
    if choice=$(dialog --stdout --title "Pilih Interface Ethernet" \
        --menu "Interface Wi-Fi tidak ditampilkan (gunakan wifi.sh)." \
        0 0 0 "${m[@]}") && [[ -n "$choice" ]]; then
      picked="${names[$choice]}"
    else
      return 1
    fi

  # 2. whiptail
  elif command -v whiptail >/dev/null 2>&1 && [[ -t 0 && -t 1 ]]; then
    local -a m=()
    for ((i=0; i<${#labels[@]}; i++)); do m+=("$i" "${labels[$i]}"); done
    if choice=$(whiptail --title "Pilih Interface Ethernet" \
        --menu "Interface Wi-Fi tidak ditampilkan (gunakan wifi.sh)." \
        0 0 0 "${m[@]}" 3>&1 1>&2 2>&3) && [[ -n "$choice" ]]; then
      picked="${names[$choice]}"
    else
      return 1
    fi

  # 3. pure-bash arrow picker
  elif [[ -t 0 ]]; then
    if choice=$(pick_arrow "Pilih Interface Ethernet:" "${labels[@]}") && [[ -n "$choice" ]]; then
      picked="${names[$choice]}"
    else
      return 1
    fi

  # 4. non-tty: numbered menu
  else
    echo "Pilih interface Ethernet:" >&2
    for ((i=0; i<${#labels[@]}; i++)); do
      printf '  [%d] %s\n' "$i" "${labels[$i]}" >&2
    done
    read -r -p "Nomor: " choice || return 1
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 0 && choice < ${#names[@]} )); then
      picked="${names[$choice]}"
    else
      return 1
    fi
  fi

  # Handle manual entry
  if [[ "$picked" == "__MANUAL__" ]]; then
    read -r -p "Nama interface: " IFACE || return 1
    [[ -n "$IFACE" ]] || return 1
  else
    IFACE="$picked"
  fi
  return 0
}

# Entry point: validasi arg, auto-pick, atau menu interaktif
pick_iface() {
  # 1. Argumen interface → validasi
  if [[ -n "$IFACE" ]]; then
    IFACE="$(normalize_iface "$IFACE")"
    ip link show dev "$IFACE" >/dev/null 2>&1 || die "Interface tidak ada: $IFACE"
    is_physical_interface "$IFACE" \
      || die "Interface $IFACE bukan physical NIC (bridge/veth/CNI/docker?). Ditolak."
    interface_is_wifi "$IFACE" \
      && die "Interface $IFACE adalah Wi-Fi. Gunakan wifi.sh untuk Wi-Fi."
    return
  fi

  # 2. Non-interactive → auto-pick
  if [[ "$AUTO_PICK" == "1" ]] || [[ ! -t 0 ]]; then
    local picked="" first_up="" cand state
    while IFS= read -r cand; do
      [[ -z "$cand" ]] && continue
      is_physical_interface "$cand" || continue
      interface_is_wifi "$cand" && continue
      state=$(ip -br link show dev "$cand" 2>/dev/null | awk '{print $2}')
      [[ "$state" == "UP" && -z "$first_up" ]] && first_up="$cand"
      [[ -z "$picked" ]] && picked="$cand"
    done < <(ip -br link show | awk -F'[[:space:]]+' '
      $1 ~ /@/ { sub(/@.*/, "", $1) }
      NF { print $1 }
    ')
    [[ -n "$first_up" ]] && picked="$first_up"
    [[ -n "$picked" ]] || die "Tidak ada physical NIC Ethernet eligible. Jalankan --list."
    IFACE="$picked"
    info "Auto-pick: $IFACE"
    return
  fi

  # 3. Interaktif: menu
  pick_iface_interactive || die "Dibatalkan oleh user."
}

# ---------- Listing / status ----------
list_eligible_ifaces() {
  local line name state ip mac
  while IFS=$'\t' read -r name state ip mac; do
    printf "  %-12s state=%-8s ip=%-18s mac=%s\n" \
      "$name" "$state" "${ip:-none}" "${mac:-?}"
  done < <(collect_eth_candidates)
}

show_status() {
  local iface="$1"
  echo "=== Status: $iface ==="
  echo "Physical NIC   : $(is_physical_interface "$iface" && echo yes || echo no)"
  echo "Wi-Fi          : $(interface_is_wifi "$iface" && echo yes || echo no)"
  echo "Link state     : $(ip -br link show dev "$iface" 2>/dev/null | awk '{print $2}')"
  echo "MAC            : $(cat "/sys/class/net/${iface}/address" 2>/dev/null || echo '?')"
  echo "IPv4 (current) : $(ip -4 -o addr show dev "$iface" 2>/dev/null | awk '{print $4}' | paste -sd ', ' - || true)"
  echo "IPv6 (current) : $(ip -6 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4}' | paste -sd ', ' - || true)"
  if has_nm && nm_manages_iface "$iface"; then
    echo "Backend        : NetworkManager"
    local nm_con
    nm_con=$(nmcli -g GENERAL.CONNECTION device show "$iface" 2>/dev/null | head -n1 || true)
    [[ "$nm_con" == "--" ]] && nm_con="<none>"
    echo "NM connection  : ${nm_con:-<none>}"
  elif has_networkd; then
    echo "Backend        : systemd-networkd (netplan)"
    local npfile
    npfile=$(grep -lE "^[[:space:]]+${iface}:[[:space:]]*$" /etc/netplan/*.yaml 2>/dev/null | tr '\n' ' ' || true)
    echo "Netplan files  : ${npfile:-<none>}"
  else
    echo "Backend        : (NM dan networkd tidak terdeteksi)"
  fi
}

# ---------- SSH guard ----------
warn_if_ssh_interface() {
  local iface="$1"
  [[ -n "${SSH_CONNECTION:-}" ]] || return 0
  local server_ip
  server_ip=$(awk '{print $3}' <<< "$SSH_CONNECTION")
  [[ -n "$server_ip" ]] || return 0

  if ip -o addr show dev "$iface" 2>/dev/null | grep -qF " ${server_ip}/"; then
    warn "Anda SSH lewat interface $iface (server IP: $server_ip)."
    warn "Perubahan bisa memutus sesi ini!"
    warn "Backend netplan: jendela 'try' 30 dtk — tidak menekan ENTER = revert otomatis."
    if (( ! ASSUME_YES )); then
      read -r -p "Lanjutkan? (y/N): " yn || yn="N"
      [[ "$yn" == [yY] ]] || die "Dibatalkan oleh user."
    fi
  fi
}

# ---------- NetworkManager backend ----------
disable_other_eth_autoconnect() {
  local new_conn="$1" con type con_if
  while IFS= read -r con; do
    [[ -z "$con" || "$con" == "$new_conn" ]] && continue
    type=$(nmcli -g connection.type con show "$con" 2>/dev/null || true)
    [[ "$type" == "802-3-ethernet" ]] || continue
    con_if=$(nmcli -g connection.interface-name con show "$con" 2>/dev/null || true)
    [[ "$con_if" == "$IFACE" ]] || continue
    nmcli con modify "$con" connection.autoconnect no 2>/dev/null || true
    info "Autoconnect dinonaktifkan: $con"
  done < <(nmcli -t -f NAME con show 2>/dev/null)
}

apply_via_nm() {
  local mode="$1"; shift || true
  local -a ips=("$@")

  local con_name="sppg-eth-${IFACE}"
  local gw="${GW_ARG:-}" dns="${DNS_ARG:-}"
  local out

  if [[ "$mode" == "static" && ${#ips[@]} -eq 0 ]]; then
    die "Mode static memerlukan minimal 1 IP"
  fi

  if nmcli -g NAME con show 2>/dev/null | grep -qxF "$con_name"; then
    nmcli con delete "$con_name" >/dev/null 2>&1 || true
    info "Menghapus profil lama: $con_name"
  fi

  if (( DRY_RUN )); then
    info "[DRY-RUN] Akan membuat NM connection '$con_name' pada $IFACE:"
    echo "  type         : ethernet"
    if [[ "$mode" == "static" ]]; then
      echo "  ipv4.method  : manual"
      echo "  ipv4.addr    : ${ips[*]}"
      [[ -n "$gw"  ]] && echo "  ipv4.gateway : $gw"
      [[ -n "$dns" ]] && echo "  ipv4.dns     : $dns"
    else
      echo "  ipv4.method  : auto"
    fi
    return 0
  fi

  if ! out=$(nmcli con add type ethernet con-name "$con_name" ifname "$IFACE" 2>&1); then
    echo "$out"
    die "nmcli con add gagal; konfigurasi lama dipertahankan."
  fi

  if [[ "$mode" == "static" ]]; then
    local addr_csv
    addr_csv=$(printf '%s,' "${ips[@]}"); addr_csv="${addr_csv%,}"
    nmcli con modify "$con_name" ipv4.method manual ipv4.addresses "$addr_csv"
    [[ -n "$gw"  ]] && nmcli con modify "$con_name" ipv4.gateway "$gw"
    [[ -n "$dns" ]] && nmcli con modify "$con_name" ipv4.dns "$(echo "$dns" | tr ',' ' ' | xargs)"
  else
    nmcli con modify "$con_name" ipv4.method auto
  fi

  if ! out=$(nmcli con up "$con_name" 2>&1); then
    echo "$out"
    warn "nmcli con up gagal. Menghapus profil yang baru."
    nmcli con delete "$con_name" >/dev/null 2>&1 || true
    die "Perubahan dibatalkan; konfigurasi lama tetap."
  fi

  disable_other_eth_autoconnect "$con_name"
  ok "Terhubung via NetworkManager: $con_name"

  if [[ "$mode" == "static" && ${#ips[@]} -gt 0 ]]; then
    local expected="${ips[0]%/*}"
    sleep 1
    if ! ip -4 -o addr show dev "$IFACE" 2>/dev/null | grep -qF "$expected/"; then
      warn "IP $expected belum muncul pada $IFACE. Cek: ip -br a show $IFACE"
    fi
  fi
}

# ---------- Netplan/networkd backend ----------
backup_netplan() {
  local stamp="$1"
  mkdir -p "$BACKUP_DIR/netplan-${stamp}"
  if compgen -G "/etc/netplan/*.yaml" >/dev/null; then
    cp -a /etc/netplan/*.yaml "$BACKUP_DIR/netplan-${stamp}/"
    tar -czf "${BACKUP_DIR}/netplan-${stamp}.tar.gz" -C /etc/netplan . 2>/dev/null || true
    info "Backup netplan: ${BACKUP_DIR}/netplan-${stamp}.tar.gz"
  fi
}

write_netplan_yaml() {
  local mode="$1"; shift || true
  local -a ips=("$@")
  local gw="${GW_ARG:-}" dns="${DNS_ARG:-}"
  local out_file="/etc/netplan/90-ganti-ip-${IFACE}.yaml"

  {
    echo "network:"
    echo "  version: 2"
    echo "  renderer: networkd"
    echo "  ethernets:"
    echo "    ${IFACE}:"
    if [[ "$mode" == "static" ]]; then
      echo "      dhcp4: false"
      echo "      addresses:"
      for ip in "${ips[@]}"; do echo "        - ${ip}"; done
      if [[ -n "$gw" ]]; then
        echo "      routes:"
        echo "        - to: default"
        echo "          via: ${gw}"
      fi
      if [[ -n "$dns" ]]; then
        echo "      nameservers:"
        echo "        addresses:"
        echo "$dns" | tr ',' '\n' | awk 'NF{printf "          - %s\n", $0}'
      fi
    else
      echo "      dhcp4: true"
    fi
  } > "$out_file"
  chmod 600 "$out_file"
  echo "$out_file"
}

warn_conflicts() {
  local out_file="$1"
  local others
  others=$(grep -lE "^[[:space:]]+${IFACE}:[[:space:]]*$" /etc/netplan/*.yaml 2>/dev/null \
           | grep -vxF "$out_file" || true)
  if [[ -n "$others" ]]; then
    warn "Interface $IFACE juga didefinisikan di file lain:"
    echo "$others" | sed 's/^/      /'
    warn "File $out_file (90-*) akan menimpa karena prioritas lebih tinggi."
  fi
}

apply_via_netplan() {
  local mode="$1"; shift || true
  local -a ips=("$@")

  if [[ "$mode" == "static" && ${#ips[@]} -eq 0 ]]; then
    die "Mode static memerlukan minimal 1 IP"
  fi

  local stamp out_file
  stamp="$(date +%Y%m%d-%H%M%S)"
  backup_netplan "$stamp"

  out_file=$(write_netplan_yaml "$mode" "${ips[@]+"${ips[@]}"}")
  warn_conflicts "$out_file"
  info "Menulis: $out_file"
  sed 's/^/    /' "$out_file"

  if (( DRY_RUN )); then
    info "[DRY-RUN] Akan menjalankan netplan generate + try. File dihapus bila gagal."
    return 0
  fi

  if ! netplan generate 2>/tmp/ganti-ip-gen.err; then
    warn "netplan generate gagal:"
    cat /tmp/ganti-ip-gen.err
    rm -f "$out_file"
    die "Perubahan dibatalkan; file dihapus."
  fi

  local try_ok=0
  if netplan try --help 2>&1 | grep -q -- '--timeout'; then
    if netplan try --timeout 30; then try_ok=1; fi
  else
    if netplan try; then try_ok=1; fi
  fi

  if (( ! try_ok )); then
    warn "netplan try di-revert atau gagal."
    warn "Menghapus $out_file agar tidak dipakai saat reboot."
    rm -f "$out_file"
    netplan generate >/dev/null 2>&1 || true
    die "Perubahan dibatalkan; konfigurasi lama tetap berlaku."
  fi

  ok "netplan apply berhasil dan dikonfirmasi."
}

# ---------- Reset ----------
do_reset() {
  local removed=0 f con

  shopt -s nullglob
  for f in /etc/netplan/90-ganti-ip-*.yaml; do
    info "Akan dihapus: $f"
    (( ! DRY_RUN )) && rm -f "$f"
    removed=1
  done
  shopt -u nullglob

  if has_nm; then
    while IFS= read -r con; do
      [[ "$con" == sppg-eth-* ]] || continue
      if [[ -n "$IFACE" && "$con" != "sppg-eth-${IFACE}" ]]; then continue; fi
      info "Akan dihapus NM connection: $con"
      (( ! DRY_RUN )) && nmcli con delete "$con" >/dev/null 2>&1 || true
      removed=1
    done < <(nmcli -t -f NAME con show 2>/dev/null)
  fi

  (( removed == 0 )) && { info "Tidak ada yang perlu dihapus."; return 0; }

  if (( DRY_RUN )); then
    info "[DRY-RUN] Tidak melakukan perubahan."
    return 0
  fi

  if has_networkd; then
    netplan generate 2>/dev/null || true
    netplan apply 2>/dev/null || true
  fi
  if has_nm; then
    systemctl restart NetworkManager 2>/dev/null || true
  fi
  ok "Reset selesai. Verifikasi: ip -br a && nmcli device status"
}

# ============================================================
# Main
# ============================================================

case "$ACTION" in
  list)
    echo "=== Physical NIC Ethernet yang eligible ==="
    list_eligible_ifaces
    echo ""
    echo "(Interface Wi-Fi tidak ditampilkan; gunakan wifi.sh untuk Wi-Fi)"
    exit 0
    ;;
  status)
    pick_iface
    show_status "$IFACE"
    exit 0
    ;;
  reset)
    do_reset
    exit 0
    ;;
esac

pick_iface
show_status "$IFACE"
echo ""

warn_if_ssh_interface "$IFACE"

# ---------- Prompt mode IP jika belum ditentukan ----------
if [[ -z "$IP_MODE" ]]; then
  echo "Mode IP:"
  echo "  [1] Static (IP tetap, multi-IP didukung)"
  echo "  [2] DHCP (otomatis dari server)"
  read -r -p "Pilih (1/2): " choice || choice=""
  case "$choice" in
    1) IP_MODE="static" ;;
    2) IP_MODE="dhcp" ;;
    *) die "Pilihan tidak valid." ;;
  esac
fi

# ---------- Kumpulkan & validasi IP untuk mode static ----------
declare -a IPS=()
if [[ "$IP_MODE" == "static" ]]; then
  if [[ -z "$IPS_ARG" ]]; then
    read -r -p "Daftar IPv4/CIDR (pisah koma, mis. 192.168.1.50/24): " IPS_ARG || die "Dibatalkan."
  fi
  [[ -n "$IPS_ARG" ]] || die "Daftar IP tidak boleh kosong."

  IFS=',' read -ra raw_ips <<< "$IPS_ARG"
  for raw in "${raw_ips[@]}"; do
    raw="$(echo "$raw" | tr -d '[:space:]')"
    [[ -z "$raw" ]] && continue
    validate_cidr "$raw" || die "CIDR tidak valid: $raw"
    IPS+=("$raw")
  done
  (( ${#IPS[@]} > 0 )) || die "Tidak ada IP valid."

  if [[ -z "$GW_ARG" ]]; then
    read -r -p "Gateway IPv4 (kosongkan jika tidak perlu): " GW_ARG || true
  fi
  if [[ -n "$GW_ARG" ]]; then
    GW_ARG="$(echo "$GW_ARG" | tr -d '[:space:]')"
    validate_ipv4 "$GW_ARG" || die "Gateway tidak valid: $GW_ARG"
  fi

  if [[ -z "$DNS_ARG" ]]; then
    read -r -p "DNS (pisah koma, kosongkan jika tidak perlu): " DNS_ARG || true
  fi
  if [[ -n "$DNS_ARG" ]]; then
    IFS=',' read -ra raw_dns <<< "$DNS_ARG"
    for d in "${raw_dns[@]}"; do
      d="$(echo "$d" | tr -d '[:space:]')"
      [[ -z "$d" ]] && continue
      validate_ipv4 "$d" || die "DNS tidak valid: $d"
    done
  fi
fi

# ---------- Pilih backend & apply ----------
echo ""
if has_nm && nm_manages_iface "$IFACE"; then
  info "Backend: NetworkManager (tidak menyentuh netplan)"
  if [[ "$IP_MODE" == "static" ]]; then
    apply_via_nm "static" "${IPS[@]}"
  else
    apply_via_nm "dhcp"
  fi
else
  if interface_is_wifi "$IFACE"; then
    die "Interface $IFACE adalah Wi-Fi dan tidak dikelola NM. Gunakan wifi.sh."
  fi
  if ! is_physical_interface "$IFACE"; then
    die "Interface $IFACE bukan physical NIC."
  fi
  info "Backend: netplan/networkd"
  if [[ "$IP_MODE" == "static" ]]; then
    apply_via_netplan "static" "${IPS[@]}"
  else
    apply_via_netplan "dhcp"
  fi
fi

echo ""
show_status "$IFACE"
echo ""
ok "Selesai. Log: $LOG_FILE"