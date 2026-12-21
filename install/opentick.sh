#!/usr/bin/env bash
# =============================================================================
#  OpenTick – Proxmox VE One-Click Installer (Browser-App im LXC)
#  Upstream: https://github.com/RitOnchain/opentick (MIT)
#  Repo:     https://github.com/HatchetMan111/OpenTradingTickServer
#
#  Liefert die offizielle OpenTick-Web-App (eine 130-KB-HTML-Datei mit
#  eingebettetem JS-Engine-Port) als statische Seite per nginx in einem
#  schlanken Debian-LXC aus. Der Browser holt Live-Kurse direkt von Binance
#  (öffentliche API, kein Key); ohne Binance-Erreichbarkeit simulierte Daten.
#
#  Warum kein natives Rattle-Binary?
#  Der Rattle-Bootstrap braucht 32 GB RAM und 4-6 Stunden (Build danach 16 GB,
#  x86-64 mit AVX2) - für einen Proxmox-LXC-Installer ungeeignet. Details im README.
#
#  Einzeiler (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)"
#
#  Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --update   |   ... " --status   |   ... " --uninstall   |   ... " --debug
#    ... " -- --non-interactive --id 150 --port 8080 --ip 192.168.1.50/24 --gateway 192.168.1.1
# =============================================================================
set -Eeuo pipefail

# ── Metadaten ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="OpenTick"
APP_SLUG="opentick"
SERVICE_NAME="opentick"
INSTALL_DIR="/opt/opentick"
WEBROOT="/var/www/opentick"
REPO_OWNER="HatchetMan111"
REPO_NAME="OpenTradingTickServer"

UPSTREAM_OWNER="RitOnchain"
UPSTREAM_NAME="opentick"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
UPSTREAM_TARBALL_URL="${UPSTREAM_TARBALL_URL:-https://codeload.github.com/${UPSTREAM_OWNER}/${UPSTREAM_NAME}/tar.gz/refs/heads/${UPSTREAM_BRANCH}}"

# shellcheck disable=SC2016  # Absicht: Literal für Ausgabe/Hinweise
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)"'

# ── Defaults (per Env/CLI überschreibbar) ────────────────────────────────────
APP_PORT="${PORT:-8080}"
PORT_SET="false"
CT_ID="${CTID:-}"
CT_HOSTNAME="${CT_HOSTNAME:-opentick}"
CT_STORAGE="${STORAGE:-}"
CT_ROOTFS="${DISK:-4}"             # GB – Debian + nginx + python3
CT_CORES="${CPU:-1}"               # vCPU
CT_MEMORY="${RAM:-512}"            # MB
CT_SWAP="${SWAP:-512}"             # MB
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${STATIC_IP:-}"             # z. B. 192.168.1.50/24, leer = DHCP
CT_GATEWAY="${GATEWAY:-}"          # z. B. 192.168.1.1
CT_PASSWORD="${CT_PASSWORD:-}"
CT_UNPRIV="${UNPRIV:-1}"           # 1 = unprivileged (empfohlen)

ACTION="install"
NON_INTERACTIVE=0
ASSUME_YES=0

# Laufzeit-Zustand
TMP_DIR=""
TEMPLATE_VOLID=""
TEMPLATE_STORAGE=""
CT_IP_ADDR=""
CURRENT_STAGE="Initialisierung"
ERROR_REPORTED="0"
TMP_DIR=$(mktemp -d /tmp/opentick-install.XXXXXX)

# ── Farben & Logging ─────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CY=$'\033[1;36m'; BOLD=$'\033[1m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CY=""; BOLD=""; CL=""
fi
info()  { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
err()   { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
header(){ printf '\n%s━━━ %s ━━━%s\n' "$CY" "$*" "$CL"; }
die() {
  local line="${BASH_LINENO[0]:-$LINENO}"
  err "$*"
  if [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error 1 "$line" "die: $*"
  fi
  exit 1
}

# ── Aufräumen & vollständige Fehlerkette ─────────────────────────────────────
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
    rm -rf "$TMP_DIR"
  fi
  return 0
}

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  ERROR_REPORTED="1"
  trap - ERR
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'Installer : %s v%s\n' "$APP_NAME" "$INSTALLER_VERSION"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf '================================================\n'
    if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1; then
      if pct status "$CT_ID" &>/dev/null; then
        printf '\n--- Container-Diagnose (%s) ---\n' "$CT_ID"
        pct status "$CT_ID" 2>&1 || true
        if pct status "$CT_ID" 2>/dev/null | grep -q running; then
          pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 || true
          pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 30 --no-pager 2>&1 || true
          pct exec "$CT_ID" -- sh -c 'tail -n 40 /var/log/opentick-setup.log 2>/dev/null || true' 2>&1 || true
          pct exec "$CT_ID" -- sh -c 'tail -n 20 /var/log/opentick/nginx-error.log 2>/dev/null || true' 2>&1 || true
        fi
      fi
    fi
    printf 'Komplette Ausgabe steht oben. Container bleibt zur Inspektion bestehen:\n'
    printf '  pct enter %s\n' "${CT_ID:-<id>}"
    printf 'Für den vollen bash -x-Trace erneut mit --debug starten.\n'
  } >&2
}

on_exit() {
  local ec=$?
  if (( ec != 0 )) && [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error "$ec" "${BASH_LINENO[0]:-$LINENO}" "(Exit ohne ERR-Trap)"
  fi
  cleanup
}
trap on_exit EXIT
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

# ── Hilfe ────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
${APP_NAME} – Proxmox-VE-Installer (v${INSTALLER_VERSION})

  ${ONE_LINER}
  bzw. lokal: bash opentick.sh [Optionen]

Aktion (ohne Angabe = Installation):
  --update             Vorhandene Installation aktualisieren (Seite neu bauen)
  --uninstall          Container stoppen und löschen
  --status             Status der Installation anzeigen
  --debug              Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive    Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  --yes, -y            Rückfragen überspringen (z. B. bei --uninstall)

Container:
  --id ID, --ctid ID   Container-ID (Default: nächste freie ID ab pvesh nextid)
  --hostname NAME      Container-Hostname (Default: ${CT_HOSTNAME})
  --storage NAME       Storage fürs rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --rootfs GB          Disk-Größe in GB (Default: ${CT_ROOTFS}, min. 4)
  --cores N            vCPUs (Default: ${CT_CORES})
  --memory MB          RAM in MB (Default: ${CT_MEMORY})
  --swap MB            Swap in MB (Default: ${CT_SWAP})
  --bridge BR          Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR            Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW         Gateway für statische IP
  --password PW        Root-Passwort des CTs (Default: automatisch generiert)
  --privileged         Privileged Container (nicht empfohlen)
  --unprivileged       Unprivileged Container (Default)

App:
  --port PORT          Web-UI-Port im Container (Default: ${APP_PORT}, 1024–65535)

Umgebungsvariablen: CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY
                    STORAGE CT_PASSWORD PORT UPSTREAM_BRANCH UPSTREAM_TARBALL_URL

Die App ist die offizielle OpenTick-Browser-App (130 KB, ein HTML-Dokument).
Live-Kurse kommen im Browser direkt von Binance; Paper-Konto und Zeichnungen
bleiben im Browser (localStorage).
EOF
}

# ── Argumente ────────────────────────────────────────────────────────────────
need_val() {
  if (( $2 < 2 )); then
    err "Option $1 braucht einen Wert."
    usage >&2
    exit 1
  fi
}

parse_args() {
  # Echtes bash -c-Muster: Optionen hinter dem schließenden Anführungszeichen
  # landen als $0 beim Script – wieder einsortieren. Bei `bash -c "..." --
  # --update` ist $0 dagegen der Trenner "--" (Optionen stehen schon in $@).
  if [[ "${0:-}" == --* && "${0:-}" != "--" ]]; then
    set -- "$0" "$@"
  fi

  local -a norm=()
  local a
  for a in "$@"; do
    if [[ "$a" == --*=* ]]; then
      norm+=("${a%%=*}" "${a#*=}")
    else
      norm+=("$a")
    fi
  done
  set -- ${norm[@]+"${norm[@]}"}

  while (($#)); do
    case "$1" in
      --id|--ctid)       need_val "$1" "$#"; CT_ID="$2"; shift 2 ;;
      --hostname)        need_val "$1" "$#"; CT_HOSTNAME="$2"; shift 2 ;;
      --storage)         need_val "$1" "$#"; CT_STORAGE="$2"; shift 2 ;;
      --rootfs)          need_val "$1" "$#"; CT_ROOTFS="$2"; shift 2 ;;
      --cores)           need_val "$1" "$#"; CT_CORES="$2"; shift 2 ;;
      --memory)          need_val "$1" "$#"; CT_MEMORY="$2"; shift 2 ;;
      --swap)            need_val "$1" "$#"; CT_SWAP="$2"; shift 2 ;;
      --bridge)          need_val "$1" "$#"; CT_BRIDGE="$2"; shift 2 ;;
      --ip)              need_val "$1" "$#"; CT_IP="$2"; shift 2 ;;
      --gateway)         need_val "$1" "$#"; CT_GATEWAY="$2"; shift 2 ;;
      --password)        need_val "$1" "$#"; CT_PASSWORD="$2"; shift 2 ;;
      --port)            need_val "$1" "$#"; APP_PORT="$2"; PORT_SET="true"; shift 2 ;;
      --privileged)      CT_UNPRIV="0"; shift ;;
      --unprivileged)    CT_UNPRIV="1"; shift ;;
      --yes|-y)          ASSUME_YES=1; shift ;;
      --non-interactive) NON_INTERACTIVE=1; ASSUME_YES=1; shift ;;
      --update)          ACTION="update"; shift ;;
      --uninstall)       ACTION="uninstall"; shift ;;
      --status)          ACTION="status"; shift ;;
      --debug|-x)        set -x; shift ;;
      --)                shift ;;
      -h|--help)         usage; exit 0 ;;
      -*)                err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
      *)                 err "Unerwartetes Argument: $1"; usage >&2; exit 1 ;;
    esac
  done
}

validate_port() {
  if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || (( APP_PORT < 1024 || APP_PORT > 65535 )); then
    die "Ungültiger Port: '$APP_PORT' (1024–65535 erwartet)."
  fi
}

validate_args() {
  local pair name val
  validate_port
  for pair in "CPU:$CT_CORES" "RAM:$CT_MEMORY" "Disk:$CT_ROOTFS" "Swap:$CT_SWAP"; do
    name="${pair%%:*}"
    val="${pair#*:}"
    if ! [[ "$val" =~ ^[0-9]+$ ]] || (( val < 1 )); then
      die "Ungültiger Wert für ${name}: '${val}' (positive Zahl erwartet)."
    fi
  done
  if (( CT_ROOTFS < 4 )); then
    die "Disk muss mindestens 4 GB groß sein (ist: ${CT_ROOTFS})."
  fi
  if [[ "$CT_UNPRIV" != "0" && "$CT_UNPRIV" != "1" ]]; then
    die "UNPRIV muss 0 oder 1 sein (ist: '$CT_UNPRIV')."
  fi
  if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || [[ ${#CT_HOSTNAME} -gt 63 ]]; then
    die "Ungültiger Hostname '$CT_HOSTNAME' (nur a–z, 0–9 und -; max. 63 Zeichen)."
  fi
  if ! [[ "$CT_BRIDGE" =~ ^[A-Za-z0-9._-]+$ ]]; then
    die "Ungültige Bridge '$CT_BRIDGE'."
  fi
  if [[ -n "$CT_IP" ]]; then
    if ! [[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]]; then
      die "Ungültige statische IP '$CT_IP' (CIDR erwartet, z. B. 192.168.1.50/24)."
    fi
    if [[ -n "$CT_GATEWAY" ]] && ! [[ "$CT_GATEWAY" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      die "Ungültiges Gateway '$CT_GATEWAY' (IPv4 erwartet)."
    fi
  elif [[ -n "$CT_GATEWAY" ]]; then
    die "--gateway erfordert eine statische IP (--ip CIDR)."
  fi
  if [[ -n "$CT_ID" ]] && ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
    die "CT-ID muss numerisch sein (ist: '$CT_ID')."
  fi
}

require_root() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  fi
}

require_pct() {
  if ! command -v pct >/dev/null 2>&1; then
    die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
  fi
}

# ── Proxmox-Helfer ───────────────────────────────────────────────────────────
id_in_use() {
  local id="$1"
  if pct status "$id" &>/dev/null; then return 0; fi
  if qm status "$id" &>/dev/null; then return 0; fi
  if pct list 2>/dev/null | awk -v id="$id" 'NR>1 && $1==id {found=1} END {exit !found}'; then return 0; fi
  if qm list 2>/dev/null | awk -v id="$id" '$1==id {found=1} END {exit !found}'; then return 0; fi
  return 1
}

find_ct_id_by_hostname() {
  local id="" cid=""
  id=$(pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $1 ~ /^[0-9]+$/ && $NF == h {print $1; exit}' || true)
  if [[ -z "$id" ]]; then
    while read -r cid; do
      [[ "$cid" =~ ^[0-9]+$ ]] || continue
      if pct config "$cid" 2>/dev/null | grep -qx "hostname: $CT_HOSTNAME"; then
        id="$cid"
        break
      fi
    done < <(pct list 2>/dev/null | awk 'NR>1 && $1 ~ /^[0-9]+$/ {print $1}' || true)
  fi
  printf '%s\n' "$id"
}

find_free_id() {
  local id=""
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"[:space:]' || true)
  if ! [[ "$id" =~ ^[0-9]+$ ]] || (( id < 100 )); then id=100; fi
  while id_in_use "$id"; do id=$((id + 1)); done
  printf '%s\n' "$id"
}

ctid_problem() {
  local id="$1"
  if ! [[ "$id" =~ ^[0-9]+$ ]]; then echo "muss numerisch sein"; return 0; fi
  if (( id < 100 || id > 999999999 )); then echo "muss zwischen 100 und 999999999 liegen"; return 0; fi
  if id_in_use "$id"; then echo "ist bereits belegt (CT oder VM)"; return 0; fi
  return 0
}

validate_ctid_for_install() {
  local id="$1" problem=""
  problem=$(ctid_problem "$id")
  if [[ -n "$problem" ]]; then
    die "Ungültige CT-ID '${id}': ${problem}."
  fi
}

get_ct_ip() {
  local id="$1" ip=""
  if [[ -n "${CT_IP_ADDR:-}" ]]; then printf '%s\n' "$CT_IP_ADDR"; return 0; fi
  if [[ -n "$CT_IP" ]]; then printf '%s\n' "${CT_IP%%/*}"; return 0; fi
  ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\./) {print $i; exit}}' || true)
  printf '%s\n' "$ip"
}

get_ct_port() {
  local id="$1" p=""
  p=$(pct exec "$id" -- cat "${INSTALL_DIR}/PORT" 2>/dev/null | tr -d '[:space:]' || true)
  if [[ "$p" =~ ^[0-9]+$ ]]; then printf '%s\n' "$p"; fi
}

wait_for_ct_ip() {
  CURRENT_STAGE="Container-Start"
  local id="$1" i ip=""
  for ((i = 1; i <= 60; i++)); do
    if [[ -n "$CT_IP" ]]; then
      ip="${CT_IP%%/*}"
      break
    fi
    ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\./) {print $i; exit}}' || true)
    if [[ -n "$ip" ]]; then break; fi
    sleep 1
  done
  if [[ -z "$ip" ]]; then
    pct status "$id" 2>&1 || true
    pct exec "$id" -- ip addr 2>&1 || true
    die "Container ${id} läuft nicht oder hat keine IPv4-Adresse erhalten."
  fi
  CT_IP_ADDR="$ip"
  ok "Container-IP: ${ip}"
}

verify_ct_started() {
  CURRENT_STAGE="Container-Start"
  local id="$1" i state=""
  for ((i = 1; i <= 20; i++)); do
    state=$(pct status "$id" 2>/dev/null || true)
    if [[ "$state" == *running* ]]; then
      ok "Container ${id} läuft"
      return 0
    fi
    sleep 1
  done
  die "Container ${id} läuft nach pct create nicht (Status: ${state:-unbekannt}).
  Häufigste Ursache: falsche Architektur des Templates (Host: $(uname -m), Template: ${TEMPLATE_VOLID:-unbekannt}).
  Prüfe: pct config ${id} | grep -E 'rootfs|arch' && pveam list ${TEMPLATE_STORAGE:-local}"
}

verify_ct_dns() {
  CURRENT_STAGE="DNS-Prüfung"
  local id="$1" ok_count=0 tries=0 host_ns="" ns_list=""
  info "Prüfe DNS im Container (3x hintereinander) ..."
  while true; do
    if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
      ok_count=$((ok_count + 1))
      if (( ok_count >= 3 )); then
        ok "DNS im Container funktioniert (3x bestätigt)"
        return 0
      fi
    else
      ok_count=0
    fi
    tries=$((tries + 1))
    if (( tries >= 10 )); then break; fi
    sleep 2
  done

  host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -n1 || true)
  ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
  if [[ -n "$host_ns" ]]; then ns_list="${host_ns} ${ns_list}"; fi
  warn "DNS im Container gestört – schreibe Fallback-Nameserver (${ns_list}) nach /etc/resolv.conf"
  # shellcheck disable=SC2086  # ns_list ist eine bewusst leerzeichengetrennte Liste
  pct exec "$id" -- sh -c "printf 'nameserver %s\n' ${ns_list} > /etc/resolv.conf"
  pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns' || true
  if pct exec "$id" -- getent hosts codeload.github.com >/dev/null 2>&1; then
    ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt"
    return 0
  fi
  die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).
  Prüfe: pct exec ${id} -- cat /etc/resolv.conf && pct exec ${id} -- ping -c2 1.1.1.1
  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
  local id="$1" state=""
  state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" == "running" ]]; then return 0; fi
  warn "Container ${id} läuft nicht (Status: ${state:-unbekannt}) – starte ihn ..."
  if ! pct start "$id"; then
    die "Container ${id} konnte nicht gestartet werden. Manuell prüfen: pct start ${id}"
  fi
  CT_IP_ADDR=""
  wait_for_ct_ip "$id"
}

resolve_ct_id_or_die() {
  if [[ -n "$CT_ID" ]]; then
    if ! [[ "$CT_ID" =~ ^[0-9]+$ ]]; then
      die "CT-ID '${CT_ID}' ist nicht numerisch."
    fi
    if ! id_in_use "$CT_ID"; then
      die "Container ${CT_ID} existiert nicht."
    fi
  else
    CT_ID=$(find_ct_id_by_hostname || true)
    if [[ -z "$CT_ID" ]]; then
      die "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden.
  Mit --id <id> angeben oder neu installieren: ${ONE_LINER}"
    fi
  fi
  CURRENT_STAGE="Container-Prüfung"
}

# ── Storage: Thin-Pools zuerst (mit Reserve), Host-Root vermeiden ────────────
select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  local listing="" names=""
  listing=$(pvesm status --content rootdir 2>/dev/null || true)
  if [[ -z "$listing" ]]; then
    die "pvesm status --content rootdir lieferte keine Storage-Liste. Läuft das Script auf einem Proxmox-Host?"
  fi
  names=$(awk 'NR>1 {print $1}' <<< "$listing")

  if [[ -n "$CT_STORAGE" ]]; then
    if [[ $'\n'"$names"$'\n' != *$'\n'"$CT_STORAGE"$'\n'* ]]; then
      die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir (pvesm status --content rootdir).
  Verfügbar: $(tr '\n' ' ' <<< "$names")"
    fi
    ok "Storage (explizit): ${CT_STORAGE}"
    return 0
  fi

  # pvesm status liefert je nach PVE-Version: KiB-Ganzzahlen (Header "Total (KiB)"),
  # "123.00 GiB"-Werte mit Einheiten-Token oder alte Byte-Werte; %-Spalte optional.
  local -a rows=()
  mapfile -t rows < <(LC_ALL=C awk '
    NR==1 {
      kib = ($0 ~ /KiB/) ? 1 : 0
      next
    }
    $3 != "active" { next }
    {
      end = NF
      if ($end ~ /%$/) end--
      unit = ""
      if ($end ~ /^[A-Za-z]+$/) { unit = $end; end-- }
      avail = $end + 0
      total = $4 + 0
      if (unit == "KiB") div = 1048576
      else if (unit == "MiB") div = 1024
      else if (unit == "GiB" || unit == "GB") div = 1
      else if (unit == "TiB" || unit == "TB") div = 1 / 1024
      else if (kib) div = 1048576
      else div = 1073741824
      tun = ($5 ~ /^[A-Za-z]+$/) ? $5 : ""
      if (tun == "KiB") tdiv = 1048576
      else if (tun == "MiB") tdiv = 1024
      else if (tun == "GiB" || tun == "GB") tdiv = 1
      else if (tun == "TiB" || tun == "TB") tdiv = 1 / 1024
      else if (kib) tdiv = 1048576
      else tdiv = 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / tdiv, avail / div
    }' <<< "$listing")

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_pick_avail="$avail_gb"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$CT_ROOTFS" \
          'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if [[ "$fits" == "1" && -z "$other_pick" ]]; then
          other_pick="$name"; other_pick_avail="$avail_gb"
        fi
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    CT_STORAGE="$thin_pick"
    ok "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    CT_STORAGE="$other_pick"
    ok "Storage automatisch gewählt: ${CT_STORAGE} (${other_pick_avail} GB frei)"
    info "Hinweis: Kein Thin-Pool mit genug Platz/Reserve – daher ${CT_STORAGE}."
  else
    info "Verfügbare Storages (Name Typ Total-GB Frei-GB):"
    for row in "${rows[@]}"; do info "  ${row}"; done
    die "Kein Storage hat genug freien Platz für ${CT_ROOTFS} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve).
  Platz schaffen, kleineres --rootfs wählen oder --storage NAME setzen."
  fi
}

choose_template_storage() {
  local listing="" names="" name=""
  listing=$(pvesm status --content vztmpl 2>/dev/null || true)
  if [[ -z "$listing" ]]; then
    die "Kein Storage mit vztmpl-Unterstützung gefunden (pvesm status --content vztmpl).
  Lege Templates auf 'local' ab oder ergänze einen passenden Storage."
  fi
  names=$(awk 'NR>1 {print $1}' <<< "$listing")
  if [[ $'\n'"$names"$'\n' == *$'\n'"local"$'\n'* ]]; then
    printf 'local\n'
    return 0
  fi
  name=$(awk 'NR>1 {print $1; exit}' <<< "$listing")
  printf '%s\n' "$name"
}

# ── Template (arch-bewusst, Debian 13 bevorzugt, 12 als Fallback) ────────────
host_arch() {
  local m=""
  m=$(uname -m 2>/dev/null || echo x86_64)
  case "$m" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) echo "$m" ;;
  esac
}

select_template() {
  CURRENT_STAGE="Template"
  local arch="" existing="" avail="" tpl="" ver="" pattern="" list=""
  arch=$(host_arch)
  info "Host-Architektur: ${arch}"
  TEMPLATE_STORAGE=$(choose_template_storage)
  info "Template-Storage: ${TEMPLATE_STORAGE}"

  # Vorhandenes Debian-13/12-Template bevorzugen (kein Download).
  list=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null || true)
  for ver in 13 12; do
    existing=$(awk '{print $1}' <<< "$list" \
      | grep -E "debian-${ver}[^ ]*standard[^ ]*_${arch}\.tar" | sort -V | tail -n1 || true)
    if [[ -n "$existing" ]]; then
      TEMPLATE_VOLID="$existing"
      ok "Template (vorhanden): ${TEMPLATE_VOLID}"
      return 0
    fi
  done

  info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || true
  avail=$(pveam available --section system 2>/dev/null || true)
  if [[ -z "$avail" ]]; then
    avail=$(pveam available 2>/dev/null || true)
  fi

  for ver in 13 12; do
    pattern="debian-${ver}[^ ]*standard[^ ]*_${arch}\\.tar"
    tpl=$(awk '{print $2}' <<< "$avail" | grep -E "$pattern" | sort -V | tail -n1 || true)
    if [[ -n "$tpl" ]]; then break; fi
  done
  if [[ -z "$tpl" ]]; then
    die "Kein Debian-13/12-Template für Architektur '${arch}' in pveam available gefunden.
  Prüfe: pveam available --section system | grep debian
  (Kein Fallback auf fremde Architektur – ein arm64-Template startet auf x86_64 nicht.)"
  fi

  info "Lade Template ${tpl} nach ${TEMPLATE_STORAGE} ..."
  pveam download "$TEMPLATE_STORAGE" "$tpl" >/dev/null 2>&1 || true
  list=$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null || true)
  TEMPLATE_VOLID=$(awk -v t="$tpl" 'index($0, t) {print $1; exit}' <<< "$list" || true)
  if [[ -z "$TEMPLATE_VOLID" ]]; then
    die "Template ${tpl} wurde nach dem Download nicht in '${TEMPLATE_STORAGE}' gefunden (pveam list)."
  fi
  ok "Template geladen: ${TEMPLATE_VOLID}"
}

# ── Interaktive Abfragen ─────────────────────────────────────────────────────
ask_text() {
  local prompt="$1" default="$2" __var="$3" answer=""
  if [[ -n "$default" ]]; then
    read -r -p "${prompt} [${default}]: " answer || answer=""
  else
    read -r -p "${prompt}: " answer || answer=""
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_positive_int() {
  local prompt="$1" default="$2" __var="$3" min="$4" max="$5" answer=""
  while true; do
    read -r -p "${prompt} [${default}]: " answer || answer=""
    answer="${answer:-$default}"
    if [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= min && answer <= max )); then
      printf -v "$__var" '%s' "$answer"
      return 0
    fi
    warn "Bitte eine Zahl zwischen ${min} und ${max} eingeben."
  done
}

ask_yes_no() {
  local prompt="$1" default="${2:-y}" answer=""
  while true; do
    read -r -p "${prompt} [j/N, Standard: ${default}]: " answer || answer=""
    answer="${answer:-$default}"
    case "${answer,,}" in
      j|ja|y|yes) return 0 ;;
      n|nein|no) return 1 ;;
      *) warn "Bitte j oder n eingeben." ;;
    esac
  done
}

prompt_install_options() {
  if (( NON_INTERACTIVE > 0 )) || (( ASSUME_YES > 0 )) || [[ ! -t 0 ]]; then
    return 0
  fi
  header "⚙️  Einstellungen (Enter = Standardwert)"
  local input="" problem=""

  ask_text "Container-ID" "$CT_ID" input
  while true; do
    problem=$(ctid_problem "$input")
    if [[ -z "$problem" ]]; then CT_ID="$input"; break; fi
    warn "CT-ID '${input}': ${problem}"
    ask_text "Container-ID" "$CT_ID" input
  done

  ask_positive_int "CPU-Kerne" "$CT_CORES" CT_CORES 1 64
  ask_positive_int "RAM in MB" "$CT_MEMORY" CT_MEMORY 256 65536
  ask_positive_int "Disk in GB" "$CT_ROOTFS" CT_ROOTFS 4 512

  if ask_yes_no "Unprivileged Container (empfohlen)?" "j"; then
    CT_UNPRIV="1"
  else
    CT_UNPRIV="0"
    warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
  fi

  ask_text "Statische IP in CIDR (leer = DHCP)" "${CT_IP:-}" CT_IP
  if [[ -n "$CT_IP" ]]; then
    ask_text "Gateway" "${CT_GATEWAY:-}" CT_GATEWAY
  fi

  ask_text "Root-Passwort für den Container (leer = generieren)" "" input
  if [[ -n "$input" ]]; then CT_PASSWORD="$input"; fi
  validate_args
}

# ── Container ────────────────────────────────────────────────────────────────
create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local ip_opt="dhcp" net="" desc=""
  if [[ -n "$CT_IP" ]]; then
    ip_opt="$CT_IP"
    if [[ -n "$CT_GATEWAY" ]]; then ip_opt+=",gw=${CT_GATEWAY}"; fi
  fi
  net="name=eth0,bridge=${CT_BRIDGE},ip=${ip_opt}"
  desc="${APP_NAME} (${APP_SLUG}) - self-hosted charting and paper-trading terminal (official browser app)"

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
    --net0 "$net"
    --nameserver "1.1.1.1 8.8.8.8"
    --unprivileged "$CT_UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --password "$CT_PASSWORD"
    --description "$desc"
  )

  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk auf ${CT_STORAGE}, unprivileged=${CT_UNPRIV}"
  if ! pct create "${args[@]}"; then
    if pct status "$CT_ID" &>/dev/null; then
      pct destroy "$CT_ID" --purge >/dev/null 2>&1 || true
    fi
    die "pct create ${CT_ID} fehlgeschlagen."
  fi
  ok "Container ${CT_ID} erstellt und gestartet"
}

# ── In-Container-Setup-Script (idempotent, install + update) ─────────────────
# QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST-Script expandiert.
# Alle dynamischen Werte kommen als Umgebungsvariablen via `pct exec -- env …`.
write_inner_script() {
  mkdir -p "$TMP_DIR"
  cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# OpenTick – In-Container-Setup (idempotent, safe für Update & Re-Run)
# Variablen via env: MODE, PORT, INSTALL_DIR, WEBROOT, TARBALL_URL,
#                    UPSTREAM_REF, INSTALLER_VERSION
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: Exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

err()  { echo "✘ $1" >&2; }
die()  { err "$1"; exit 1; }

: "${MODE:?MODE fehlt (env)}"
: "${PORT:?PORT fehlt (env)}"
: "${INSTALL_DIR:?INSTALL_DIR fehlt (env)}"
: "${WEBROOT:?WEBROOT fehlt (env)}"
: "${TARBALL_URL:?TARBALL_URL fehlt (env)}"
: "${UPSTREAM_REF:=main}"
: "${INSTALLER_VERSION:=unbekannt}"

mkdir -p /var/log
exec > >(tee /var/log/opentick-setup.log) 2>&1

WORK="$(mktemp -d /tmp/opentick-build.XXXXXX)"
cleanup_inner() { rm -rf "$WORK"; }
trap 'cleanup_inner' EXIT

apt_get() { apt-get "$@" || apt-get -o APT::Sandbox::User=root "$@"; }

echo ">>> [1/6] Basis-Pakete installieren (curl, tar, python3, nginx) ..."
apt_get update -qq
apt_get install -y -qq --no-install-recommends ca-certificates curl tar python3 nginx
command -v python3 >/dev/null 2>&1 || die "python3 fehlt nach apt-Installation."
command -v nginx >/dev/null 2>&1 || die "nginx fehlt nach apt-Installation."

echo ">>> [2/6] OpenTick-Quellen laden: ${TARBALL_URL}"
if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 "${TARBALL_URL}" -o "${WORK}/opentick.tar.gz"; then
  die "Download des OpenTick-Tarballs fehlgeschlagen (${TARBALL_URL})."
fi
[[ -s "${WORK}/opentick.tar.gz" ]] || die "Tarball ist leer."
tar -xzf "${WORK}/opentick.tar.gz" -C "${WORK}"
SRC="$(find "${WORK}" -maxdepth 1 -mindepth 1 -type d -name 'opentick-*' | head -n1 || true)"
[[ -n "${SRC}" && -d "${SRC}" ]] || die "Entpacktes OpenTick-Verzeichnis nicht gefunden."
for f in web/terminal.src.html web/engine.js tools/build_html.py; do
  [[ -f "${SRC}/${f}" ]] || die "Upstream-Datei fehlt: ${f} (Repo-Struktur geändert?)"
done

echo ">>> [3/6] Terminal-Seite aus den Quellen bauen (tools/build_html.py) ..."
( cd "${SRC}" && python3 tools/build_html.py ) || die "build_html.py fehlgeschlagen."
[[ -s "${SRC}/docs/index.html" ]] || die "docs/index.html wurde nicht erzeugt."
grep -qF '<canvas id="chart"' "${SRC}/docs/index.html" || die "Gebaute Seite enthält kein Chart-Canvas."
grep -qF 'LocalBackend' "${SRC}/docs/index.html" || die "Gebaute Seite enthält die Browser-Engine nicht."

echo ">>> [4/6] Mobile-Overrides einarbeiten (<= 900px, Touch, kein H-Scroll) ..."
cat > "${WORK}/mobile.css" <<'CSSEOF'
/* OpenTick-Proxmox mobile override (nur <= 900px) */
html,body{overflow-x:clip;overscroll-behavior-x:none}
@media (max-width:900px){
  body{grid-template-columns:minmax(0,1fr);grid-template-rows:auto minmax(0,1fr) auto;padding-top:env(safe-area-inset-top)}
  body>*{min-width:0}
  header,.ftop,.pane,.ticket{overscroll-behavior-x:contain}
  footer{padding-bottom:env(safe-area-inset-bottom)}
  input,select,textarea{font-size:16px}
  .ind-menu input[type=number]{width:72px;min-height:40px;font-size:16px}
  .tbl input{width:104px}
  .sym-btn,.tfs button,.hbtn,.gh,.follow,.rail button,.tabs button,.bs button,.seg button,
  .field button,.presets button,.submit,.act,.replay-bar button,.float-tools button,.maker .x,
  .ind-menu label,.menu .row{min-height:40px}
  .sym-btn,.hbtn,.gh,.follow,.menu .row,.ind-menu label{display:inline-flex;align-items:center}
  .gh{min-width:40px;justify-content:center}
  .rail button{width:40px}
  .field button{width:40px;height:40px}
  .tfs button,.hbtn{padding-left:10px;padding-right:10px}
  .float-tools .c{width:28px;height:28px;margin:6px}
  .maker{flex-wrap:wrap}
  .maker>div{flex:1 1 150px;min-width:0}
  .maker .x{min-width:40px;padding:0}
}
CSSEOF
python3 - "${SRC}/docs/index.html" "${WORK}/mobile.css" "${WORK}/index.patched.html" <<'PYEOF'
import sys
html_path, css_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(html_path, encoding="utf-8") as f:
    html = f.read()
with open(css_path, encoding="utf-8") as f:
    css = f.read().strip()
marker = "OpenTick-Proxmox mobile override"
if marker not in html:
    if html.count("</style>") != 1:
        sys.exit("index.html: </style>-Marker nicht eindeutig (%d)" % html.count("</style>"))
    html = html.replace("</style>", css + "\n</style>", 1)
if marker not in html:
    sys.exit("Mobile-Override wurde nicht eingefügt.")
with open(out_path, "w", encoding="utf-8") as f:
    f.write(html)
PYEOF
[[ -s "${WORK}/index.patched.html" ]] || die "Mobile-Override-Ausgabe fehlt."

echo ">>> [5/6] Seite nach ${WEBROOT} ausrollen und VERSION schreiben ..."
mkdir -p "${WEBROOT}" "${INSTALL_DIR}"
cp "${WORK}/index.patched.html" "${WEBROOT}/index.html.new"
chmod 0644 "${WEBROOT}/index.html.new"
mv -f "${WEBROOT}/index.html.new" "${WEBROOT}/index.html"
chmod 0755 "${WEBROOT}"
SHA="$(sha256sum "${WEBROOT}/index.html" | awk '{print $1}')"
printf '%s\n' "${PORT}" > "${INSTALL_DIR}/PORT"
cat > "${INSTALL_DIR}/VERSION" <<VER
app=OpenTick
installer=${INSTALLER_VERSION}
upstream=${UPSTREAM_OWNER:-RitOnchain}/${UPSTREAM_NAME:-opentick}
upstream_ref=${UPSTREAM_REF}
mode=${MODE}
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sha256=${SHA}
VER

echo ">>> [6/6] nginx-Konfiguration + systemd-Service ..."
systemctl disable --now nginx.service >/dev/null 2>&1 || true
mkdir -p /etc/opentick /var/log/opentick
cat > /etc/opentick/nginx.conf <<NGINX
worker_processes 1;
pid /run/opentick-nginx.pid;
error_log /var/log/opentick/nginx-error.log;
events { worker_connections 256; }
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log /var/log/opentick/nginx-access.log;
    server {
        listen ${PORT};
        listen [::]:${PORT};
        server_name _;
        root ${WEBROOT};
        index index.html;
        location = /index.html {
            add_header Cache-Control "no-store" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
            try_files \$uri =404;
        }
        location / { try_files \$uri \$uri/ =404; }
    }
}
NGINX

cat > "/etc/systemd/system/${SERVICE_NAME:-opentick}.service" <<UNIT
[Unit]
Description=OpenTick - self-hosted charting and paper-trading terminal (static web app)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/sbin/nginx -g 'daemon off;' -c /etc/opentick/nginx.conf
ExecReload=/usr/sbin/nginx -s reload -c /etc/opentick/nginx.conf
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable opentick.service >/dev/null 2>&1 || true
systemctl restart opentick.service

READY=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if systemctl is-active --quiet opentick.service; then
    CODE="$(curl -sL --max-time 5 -o "${WORK}/check.html" -w '%{http_code}' "http://127.0.0.1:${PORT}/" || true)"
    if [[ "${CODE}" == "200" ]] && grep -qF '<canvas id="chart"' "${WORK}/check.html"; then
      READY=1
      break
    fi
  fi
  sleep 1
done
if [[ "${READY}" != "1" ]]; then
  err "opentick.service/HTTP-Check im Container fehlgeschlagen."
  systemctl status opentick.service --no-pager -l || true
  journalctl -u opentick.service -n 40 --no-pager || true
  cat /var/log/opentick/nginx-error.log 2>/dev/null || true
  exit 1
fi
CTYPE="$(curl -sL --max-time 5 -o /dev/null -w '%{content_type}' "http://127.0.0.1:${PORT}/" || true)"
[[ "${CTYPE}" == text/html* ]] || die "Content-Type der Seite ist '${CTYPE}' (erwartet text/html)."
echo "OK: OpenTick ${MODE} abgeschlossen (Port ${PORT}, sha256 ${SHA:0:12}...)."
INNEREOF
  chmod +x "$TMP_DIR/setup-inner.sh"
}

run_inner() {
  local id="$1"
  CURRENT_STAGE="App-Installation im Container"
  write_inner_script
  pct push "$id" "$TMP_DIR/setup-inner.sh" /root/opentick-setup-inner.sh
  pct exec "$id" -- env \
    MODE="$ACTION" \
    PORT="$APP_PORT" \
    INSTALL_DIR="$INSTALL_DIR" \
    WEBROOT="$WEBROOT" \
    TARBALL_URL="$UPSTREAM_TARBALL_URL" \
    UPSTREAM_REF="$UPSTREAM_BRANCH" \
    INSTALLER_VERSION="$INSTALLER_VERSION" \
    bash /root/opentick-setup-inner.sh
}

# ── Verifikation ─────────────────────────────────────────────────────────────
verify_installation() {
  CURRENT_STAGE="Verifikation"
  local id="$1" ip="$2" active="" code="" body=""
  header "Verifikation"

  active=$(pct exec "$id" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null | tr -d '[:space:]' || true)
  if [[ "$active" == "active" ]]; then
    ok "systemctl is-active ${SERVICE_NAME} → active"
  else
    die "Service ${SERVICE_NAME} ist nicht aktiv (Status: ${active:-unbekannt})."
  fi

  code=$(pct exec "$id" -- curl -sL --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${APP_PORT}/" 2>/dev/null || true)
  if [[ "$code" == "200" ]]; then
    ok "Web-UI im Container: HTTP 200 (Port ${APP_PORT})"
  else
    die "Web-UI im Container antwortet mit HTTP ${code:-000} (Port ${APP_PORT})."
  fi

  body="$TMP_DIR/verify-body.html"
  code=$(curl -sL --max-time 8 -o "$body" -w '%{http_code}' "http://${ip}:${APP_PORT}/" 2>/dev/null || true)
  if [[ "$code" != "200" ]]; then
    die "Web-UI vom Host nicht erreichbar: http://${ip}:${APP_PORT}/ → HTTP ${code:-000}."
  fi
  if ! grep -qF '<canvas id="chart"' "$body" 2>/dev/null || ! grep -qF 'OpenTick-Proxmox mobile override' "$body" 2>/dev/null; then
    die "Antwort von http://${ip}:${APP_PORT}/ ist nicht die erwartete OpenTick-Seite (Canvas/Mobile-Override fehlt)."
  fi
  ok "Web-UI vom Host erreichbar: http://${ip}:${APP_PORT}/ (HTTP 200, OpenTick-Seite inkl. Mobile-Override)"
}

print_summary() {
  local ip="$1" storage_info=""
  storage_info=$(pct config "$CT_ID" 2>/dev/null \
    | awk -F': ' '/^rootfs/ {split($2, a, ":"); print a[1]; exit}' || true)
  [[ -n "$storage_info" ]] || storage_info="$CT_STORAGE"
  echo
  echo "${BOLD}╔══════════════════════════════════════════════════════════════╗${CL}"
  echo "${BOLD}║  ✔ OpenTick ist installiert und läuft                        ║${CL}"
  echo "${BOLD}╚══════════════════════════════════════════════════════════════╝${CL}"
  echo -e "  Web-UI    : ${GN}http://${ip}:${APP_PORT}/${CL}"
  echo "  Container : ${CT_ID} (${CT_HOSTNAME}) – ${CT_CORES} vCPU / ${CT_MEMORY} MB RAM / ${CT_ROOTFS} GB Disk (${storage_info})"
  echo "  Service   : ${SERVICE_NAME}.service (nginx, Restart=always, onboot=1)"
  if [[ -n "$CT_PASSWORD" ]]; then
    echo "  Root-PW   : ${CT_PASSWORD} (wird einmal angezeigt – danach ändern!)"
  fi
  echo
  echo "  App: offizielle OpenTick-Browser-App (130 KB, eine HTML-Seite)."
  echo "       Live-Kurse holt dein Browser direkt von Binance (öffentliche API, kein Key);"
  echo "       sonst simuliert. Paper-Konto/Zeichnungen bleiben im Browser (localStorage)."
  echo "  Repo: https://github.com/${REPO_OWNER}/${REPO_NAME}"
  echo
  echo "  Update    : ${ONE_LINER} --update"
  echo "  Status    : ${ONE_LINER} --status"
  echo "  Deinstall : ${ONE_LINER} --uninstall"
  echo "  Logs      : pct exec ${CT_ID} -- journalctl -u ${SERVICE_NAME} -f"
  echo "  Konsole   : pct enter ${CT_ID}"
}

# ── Install ──────────────────────────────────────────────────────────────────
do_install() {
  CURRENT_STAGE="Initialisierung"
  header "◢ OpenTick – Installation (Browser-App im LXC)"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_root
  require_pct
  validate_args

  local existing=""
  existing=$(find_ct_id_by_hostname || true)
  if [[ -n "$existing" ]]; then
    if [[ -z "$CT_ID" || "$CT_ID" == "$existing" ]]; then
      warn "Container ${existing} (${CT_HOSTNAME}) existiert bereits – führe Update aus."
      CT_ID="$existing"
      ACTION="update"
      do_update
      return 0
    fi
    die "Ein anderer Container (${existing}) trägt bereits den Hostnamen '${CT_HOSTNAME}'.
  Update: ${ONE_LINER} --update   |   Anderer Hostname: --hostname NAME"
  fi

  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(find_free_id)
    info "Nächste freie CT-ID: ${CT_ID}"
  else
    [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "CT-ID muss numerisch sein (ist: '${CT_ID}')."
    if id_in_use "$CT_ID"; then
      die "ID ${CT_ID} ist bereits belegt (CT oder VM) – bitte freie ID wählen (--id N)."
    fi
  fi

  prompt_install_options

  if id_in_use "$CT_ID"; then
    local owner=""
    owner=$(find_ct_id_by_hostname || true)
    if [[ "$CT_ID" == "$owner" ]]; then
      CT_ID="$owner"
      ACTION="update"
      do_update
      return 0
    fi
    die "ID ${CT_ID} ist bereits belegt (CT oder VM)."
  fi
  [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "CT-ID muss numerisch sein (ist: '${CT_ID}')."
  validate_args

  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null | tr -d '/+=' | cut -c1-16 || true)
    if [[ -z "$CT_PASSWORD" ]]; then CT_PASSWORD="opentick-$(date +%s)"; fi
  fi

  select_storage
  select_template
  create_container
  verify_ct_started "$CT_ID"
  wait_for_ct_ip "$CT_ID"
  verify_ct_dns "$CT_ID"
  run_inner "$CT_ID"
  verify_installation "$CT_ID" "$CT_IP_ADDR"
  print_summary "$CT_IP_ADDR"
}

# ── Update ───────────────────────────────────────────────────────────────────
do_update() {
  CURRENT_STAGE="Update"
  header "🔄 OpenTick – Update"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_root
  require_pct
  validate_args
  resolve_ct_id_or_die
  ensure_ct_running "$CT_ID"

  if [[ "$PORT_SET" != "true" ]]; then
    local detected=""
    detected=$(get_ct_port "$CT_ID")
    if [[ -n "$detected" ]]; then APP_PORT="$detected"; fi
  fi
  if ! [[ "$APP_PORT" =~ ^[0-9]+$ ]] || (( APP_PORT < 1024 || APP_PORT > 65535 )); then
    APP_PORT="8080"
  fi

  local old_version="" old_sha="" new_version="" new_sha=""
  old_version=$(pct exec "$CT_ID" -- cat "${INSTALL_DIR}/VERSION" 2>/dev/null || true)
  old_sha=$(printf '%s\n' "$old_version" | sed -n 's/^sha256=//p' | head -n1)

  verify_ct_dns "$CT_ID"
  run_inner "$CT_ID"
  CT_IP_ADDR=$(get_ct_ip "$CT_ID")
  verify_installation "$CT_ID" "$CT_IP_ADDR"

  new_version=$(pct exec "$CT_ID" -- cat "${INSTALL_DIR}/VERSION" 2>/dev/null || true)
  new_sha=$(printf '%s\n' "$new_version" | sed -n 's/^sha256=//p' | head -n1)
  if [[ -n "$old_sha" && "$old_sha" == "$new_sha" ]]; then
    info "Seite unverändert (sha256 ${new_sha:0:12}...)."
  elif [[ -n "$new_sha" ]]; then
    ok "Seite aktualisiert (${old_sha:0:12}... → ${new_sha:0:12}...)."
  fi
  print_summary "$CT_IP_ADDR"
}

# ── Status ───────────────────────────────────────────────────────────────────
do_status() {
  CURRENT_STAGE="Status"
  header "📊 OpenTick – Status"
  info "Installer-Version: v${INSTALLER_VERSION}"
  require_root
  require_pct

  local ct_id=""
  if [[ -n "$CT_ID" ]]; then
    [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "CT-ID '${CT_ID}' ist nicht numerisch."
    if ! id_in_use "$CT_ID"; then
      warn "Container ${CT_ID} existiert nicht."
      return 0
    fi
    ct_id="$CT_ID"
  else
    ct_id=$(find_ct_id_by_hostname || true)
    if [[ -z "$ct_id" ]]; then
      warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden."
      info "Installieren: ${ONE_LINER}"
      return 0
    fi
  fi
  CT_ID="$ct_id"

  local state=""
  state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
  echo "Container : ${ct_id} (${CT_HOSTNAME}) – ${state:-unbekannt}"
  if [[ "$state" != "running" ]]; then
    warn "Container läuft nicht – Service/Web-UI ohne Start nicht prüfbar."
    info "Starten: pct start ${ct_id}"
    return 0
  fi

  if pct exec "$ct_id" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    ok "Service   : ${SERVICE_NAME} aktiv"
  else
    err "Service   : ${SERVICE_NAME} NICHT aktiv"
    info "Logs: pct exec ${ct_id} -- journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
  fi

  local port=""
  port=$(get_ct_port "$ct_id")
  if [[ -z "$port" ]]; then port="$APP_PORT"; fi

  local ip=""
  ip=$(get_ct_ip "$ct_id")
  echo "IP        : ${ip:-—}"
  if [[ -n "$ip" ]]; then
    local code=""
    code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip}:${port}/" || true)
    if [[ "$code" == "200" ]]; then
      ok "Web-UI    : http://${ip}:${port}/ (HTTP 200)"
    else
      warn "Web-UI    : http://${ip}:${port}/ (HTTP ${code:-000})"
    fi
  fi

  local ver=""
  ver=$(pct exec "$ct_id" -- cat "${INSTALL_DIR}/VERSION" 2>/dev/null || true)
  if [[ -n "$ver" ]]; then
    echo "Version   :"
    printf '%s\n' "$ver" | sed 's/^/            /'
  fi
  return 0
}

# ── Uninstall ────────────────────────────────────────────────────────────────
do_uninstall() {
  CURRENT_STAGE="Deinstallation"
  header "🗑️  OpenTick – Deinstallation"
  require_root
  require_pct

  if [[ -n "$CT_ID" ]]; then
    [[ "$CT_ID" =~ ^[0-9]+$ ]] || die "CT-ID '${CT_ID}' ist nicht numerisch."
    if ! id_in_use "$CT_ID"; then
      warn "Container ${CT_ID} existiert nicht – nichts zu tun."
      return 0
    fi
  else
    CT_ID=$(find_ct_id_by_hostname || true)
    if [[ -z "$CT_ID" ]]; then
      warn "Kein Container mit Hostname '${CT_HOSTNAME}' gefunden – nichts zu tun."
      return 0
    fi
  fi

  warn "Container ${CT_ID} (${CT_HOSTNAME}) wird GESTOPPT und GELÖSCHT."
  info "Hinweis: Zeichnungen/Paper-Konto liegen im Browser (localStorage), nicht im CT."
  if (( ASSUME_YES == 0 )); then
    local answer=""
    if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
      die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.
  Erzwingen: ${ONE_LINER} --uninstall --yes"
    fi
    if [[ "${answer,,}" != "ja" && "${answer,,}" != "j" ]]; then
      info "Abgebrochen – nichts gelöscht."
      return 0
    fi
  fi

  pct stop "$CT_ID" >/dev/null 2>&1 || true
  if ! pct destroy "$CT_ID" --purge; then
    die "Container ${CT_ID} konnte nicht gelöscht werden."
  fi
  ok "Container ${CT_ID} gelöscht."
}

# ── Hauptablauf ──────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  case "$ACTION" in
    update)    do_update ;;
    status)    do_status ;;
    uninstall) do_uninstall ;;
    install)   do_install ;;
  esac
}

main "$@"
