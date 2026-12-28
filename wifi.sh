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

# ---------- Parsing & picker SSID ----------

# nmcli -t meng-escape ':' -> '\:' dan '\' -> '\\'
# Fungsi ini unescape satu field dengan benar (char-by-char)
unescape_nmcli_field() {
  local s="$1" out="" c
  while [[ -n "$s" ]]; do
    c="${s:0:1}"; s="${s:1}"
    if [[ "$c" == '\' && -n "$s" ]]; then
      out+="${s:0:1}"; s="${s:1}"
    else
      out+="$c"
    fi
  done
  printf '%s' "$out"
}

# Output: "ssid<TAB>signal<TAB>security" per baris, terurut unik
collect_ssids() {
  if command -v nmcli >/dev/null 2>&1 && has_nm; then
    # Parser manual: awk -F: akan salah untuk SSID ber-':'
    nmcli -t -f SSID,SIGNAL,SECURITY dev wifi list ifname "$IFACE" 2>/dev/null \
      | awk '
          function split_escaped(line, arr,    n, cur, i, c, idx) {
            n = length(line); cur = ""; idx = 0
            for (i = 1; i <= n; i++) {
              c = substr(line, i, 1)
              if (c == "\\" && i < n) { cur = cur substr(line, i+1, 1); i++ }
              else if (c == ":")      { idx++; arr[idx] = cur; cur = "" }
              else                    { cur = cur c }
            }
            idx++; arr[idx] = cur
            return idx
          }
          {
            n = split_escaped($0, f)
            if (n >= 3 && f[1] != "") {
              sec = f[3]
              for (i = 4; i <= n; i++) sec = sec ":" f[i]
              print f[1] "\t" f[2] "\t" sec
            }
          }
        ' | sort -u
  elif command -v iw >/dev/null 2>&1; then
    iw dev "$IFACE" scan 2>/dev/null | awk '
      function flush() {
        if (ssid != "")
          printf "%s\t%s\t%s\n", ssid, sig, (sec == "" ? "OPEN" : sec)
        ssid = ""; sig = ""; sec = ""
      }
      /^BSS /          { flush(); next }
      /^[ \t]*signal:/ {
        sig = $0
        sub(/^[^:]*:[ \t]*/, "", sig)     # buang prefix "signal:"
        sub(/[ \t]*dBm.*/, "", sig)        # buang satuan & sisa
      }
      /^[ \t]*SSID:/   { sub(/^[ \t]*SSID:[ \t]*/,""); ssid = $0 }
      /RSN:/           { sec = "WPA2/3" }
      /WPA:/           { if (sec == "") sec = "WPA" }
      /capability:/    { if ($0 !~ /Privacy/ && sec == "") sec = "OPEN" }
      END              { flush() }
    ' | awk -F'\t' 'NF>=3 && $1!=""' | sort -u
  fi
}

# Bersihkan karakter kontrol untuk display (SSID bisa aneh)
sanitize_label() {
  printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037\177' | cut -c1-50
}

# Arrow-key picker pure bash. Echo index ke stdout.
# Arrow-key picker pure bash. Menu → stderr, hasil (index) → stdout.
pick_arrow() {
  local prompt="$1"; shift
  local -a items=("$@")
  local n=${#items[@]}
  (( n > 0 )) || return 1
  local sel=0 key rest lines=0 i

  # Semua output menu ke stderr, karena caller pakai $(pick_arrow ...)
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
        printf '\033[%dA\033[J' "$lines" >&2   # bersihkan menu
        return 1 ;;
    esac
  done
  tput cnorm >&2 2>/dev/null || true
  printf '\033[%dA\033[J' "$lines" >&2   # kembali ke atas menu, bersihkan
  echo "$sel"
}

declare -g SSID="" SEC=""
# Set global SSID & SEC. Return 0 jika dipilih, 1 jika batal.
pick_ssid() {
  local -a raw=("$@")
  local -a ssids=() secs=() labels=()
  local line s sig sec

  for line in "${raw[@]}"; do
    IFS=$'\t' read -r s sig sec <<< "$line"
    [[ -z "$s" ]] && continue
    ssids+=("$s")
    secs+=("$sec")
    labels+=("$(sanitize_label "$s")   [${sig:-?} dBm · ${sec:-OPEN}]")
  done
  ssids+=("__MANUAL__"); secs+=(""); labels+=("(Ketik SSID manual / hidden)")

  local choice=""

  # 1. dialog
  if command -v dialog >/dev/null 2>&1 && [[ -t 0 && -t 1 ]]; then
    local -a m=() i
    for ((i=0; i<${#labels[@]}; i++)); do m+=("$i" "${labels[$i]}"); done
    if choice=$(dialog --stdout --title "Pilih SSID Wi-Fi" \
        --menu "Navigasi: ↑/↓, Enter=pilih, Esc=batal" 0 0 0 "${m[@]}") && [[ -n "$choice" ]]; then
      SSID="${ssids[$choice]}"; SEC="${secs[$choice]}"; return 0
    fi
    return 1
  fi

  # 2. whiptail
  if command -v whiptail >/dev/null 2>&1 && [[ -t 0 && -t 1 ]]; then
    local -a m=() i
    for ((i=0; i<${#labels[@]}; i++)); do m+=("$i" "${labels[$i]}"); done
    if choice=$(whiptail --title "Pilih SSID Wi-Fi" \
        --menu "Navigasi: ↑/↓, Enter=pilih, Esc=batal" 0 0 0 "${m[@]}" 3>&1 1>&2 2>&3) \
       && [[ -n "$choice" ]]; then
      SSID="${ssids[$choice]}"; SEC="${secs[$choice]}"; return 0
    fi
    return 1
  fi

  # 3. pure bash arrow picker
  if [[ -t 0 ]]; then
    if choice=$(pick_arrow "Pilih SSID Wi-Fi:" "${labels[@]}") && [[ -n "$choice" ]]; then
      SSID="${ssids[$choice]}"; SEC="${secs[$choice]}"; return 0
    fi
    return 1
  fi

  # 4. non-tty: numbered menu
  local i
  for ((i=0; i<${#labels[@]}; i++)); do
    printf '  [%d] %s\n' "$i" "${labels[$i]}"
  done
  read -r -p "Pilih nomor: " choice || return 1
  if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 0 && choice < ${#ssids[@]} )); then
    SSID="${ssids[$choice]}"; SEC="${secs[$choice]}"; return 0
  fi
  return 1
}

# ---------- Main ----------
ip link set "$IFACE" up 2>/dev/null || true
show_current_wifi
echo ""

# Rescan dulu
if command -v nmcli >/dev/null 2>&1 && has_nm; then
  nmcli dev wifi rescan ifname "$IFACE" 2>/dev/null || true
  sleep 2
fi

echo ""
echo "=== Memilih SSID Wi-Fi ==="
mapfile -t SSID_LIST < <(collect_ssids)

# SSID=""; SEC=""
if (( ${#SSID_LIST[@]} > 0 )); then
  if ! pick_ssid "${SSID_LIST[@]}"; then
    echo "[!] Dibatalkan oleh user."
    exit 1
  fi
else
  echo "[!] Tidak ada SSID terdeteksi; masukkan manual."
  read -r -p "SSID: " SSID || true
fi

# Jika user pilih "(Ketik SSID manual / hidden)"
if [[ "${SSID:-}" == "__MANUAL__" ]]; then
  read -r -p "Masukkan SSID: " SSID || true
fi
[[ -z "${SSID:-}" ]] && die "SSID tidak boleh kosong."

# Info keamanan — bantu user tahu harus isi password atau tidak
if [[ -z "${SEC:-}" || "${SEC}" == "OPEN" ]]; then
  echo "[*] SSID tampak terbuka (tanpa enkripsi); kosongkan password jika memang OPEN."
else
  echo "[*] Keamanan terdeteksi: ${SEC}"
fi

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