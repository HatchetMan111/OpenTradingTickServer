#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="OpenTick"
APP_SLUG="opentick"
APP_PORT="8080"
REPO_URL="https://github.com/RitOnchain/opentick.git"
RATTLE_REPO_URL="https://github.com/anthropics/rattle.git"
REPO_BRANCH="main"
RATTLE_BRANCH="main"
INSTALL_DIR="/opt/${APP_SLUG}"
RATTLE_DIR="/opt/rattle"
SERVICE_NAME="${APP_SLUG}"
HEALTH_PATH="/api/health"
BAZELISK_VERSION="v1.31.0"

DEFAULT_CPU=12
DEFAULT_RAM=32768
DEFAULT_DISK=100
DEFAULT_SWAP=8192
DEFAULT_BRIDGE="vmbr0"
DEFAULT_OS="debian"
DEFAULT_OS_VERSION="12"

CTID="${CTID:-}"
CPU="${CPU:-$DEFAULT_CPU}"
RAM="${RAM:-$DEFAULT_RAM}"
DISK="${DISK:-$DEFAULT_DISK}"
SWAP="${SWAP:-$DEFAULT_SWAP}"
UNPRIV="${UNPRIV:-1}"
BRIDGE="${BRIDGE:-$DEFAULT_BRIDGE}"
STATIC_IP="${STATIC_IP:-}"
GATEWAY="${GATEWAY:-}"
CT_PASSWORD="${CT_PASSWORD:-}"
OPENTICK_TOKEN="${OPENTICK_TOKEN:-}"
STORAGE="${STORAGE:-}"
TEMPLATE_VOLID=""
CT_IP=""
NON_INTERACTIVE=0
ACTION="install"
CURRENT_STAGE="Initialisierung"

if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*"; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }

on_error() {
  local exit_code=$1 line=$2 cmd=$3
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CTID:-<noch nicht gesetzt>}"
    printf '================================================\n'
    printf 'Komplette Ausgabe steht oben. Für den vollen Trace erneut mit --debug starten.\n'
  } >&2
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE

  bash $0 [Optionen]

Optionen:
  --update           Vorhandene Installation aktualisieren (statt neu installieren)
  --debug            Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive  Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help         Diese Hilfe

Umgebungsvariablen: CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY
                    STORAGE CT_PASSWORD OPENTICK_TOKEN

Hinweise: OpenTick benötigt x86-64 mit AVX2. Der Rattle-Bootstrap benötigt
mindestens 32 GB RAM und 100 GB Disk und kann 4–6 Stunden dauern.
EOF
}

while (($#)); do
  case "$1" in
    --update)          ACTION="update" ;;
    --debug|-x)        set -x ;;
    --non-interactive) NON_INTERACTIVE=1 ;;
    -h|--help)         usage; exit 0 ;;
    *)                 msg_err "Unbekannte Option: $1"; usage; exit 1 ;;
  esac
  shift
done

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || {
    msg_err "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
    exit 1
  }
  command -v pct >/dev/null || {
    msg_err "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
    exit 1
  }
  [[ $(uname -m) == "x86_64" ]] || {
    msg_err "OpenTick wird nur auf x86-64 unterstützt (erkannt: $(uname -m))."
    exit 1
  }
}

ask() {
  local prompt=$1 default=$2 __var=$3 answer=""
  if ((NON_INTERACTIVE)); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer
  else
    read -erp "${prompt}: " answer
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() {
  local prompt=$1 default=${2:-n} answer=""
  if ((NON_INTERACTIVE)); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[0-9]+$ ]] || id=100
  while pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; do
    ((id++))
  done
  printf '%s\n' "$id"
}

validate_ctid() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || { msg_err "CTID muss numerisch sein."; return 1; }
  ((id >= 100 && id <= 999999999)) || {
    msg_err "CTID muss zwischen 100 und 999999999 liegen."
    return 1
  }
  if pct status "$id" &>/dev/null || qm status "$id" &>/dev/null; then
    msg_err "ID $id ist bereits belegt (CT oder VM)."
    return 1
  fi
  return 0
}

select_storage() {
  if [[ -n "$STORAGE" ]]; then
    pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' \
      | grep -qx "$STORAGE" || {
        msg_err "Storage '$STORAGE' existiert nicht oder unterstützt kein rootdir."
        exit 1
      }
    msg_warn "Storage '${STORAGE}' explizit vorgegeben – Platz/Reserve selbst geprüft?"
    return
  fi

  local -a rows=()
  mapfile -t rows < <(pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR==1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4
      avail = $(NF-1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }')

  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  local row name type total_gb avail_gb reserve_gb fits
  for row in "${rows[@]}"; do
    read -r name type total_gb avail_gb <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve_gb=$(LC_ALL=C awk -v t="$total_gb" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" -v r="$reserve_gb" \
          'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        ((fits)) && [[ -z "$thin_pick" ]] && { thin_pick="$name"; thin_pick_avail="$avail_gb"; }
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail_gb" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        ((fits)) && [[ -z "$other_pick" ]] && { other_pick="$name"; other_pick_avail="$avail_gb"; }
        ;;
    esac
  done

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleinere Disk wählen oder STORAGE explizit setzen."
    exit 1
  fi
}

select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null

  local tpl
  tpl=$(pveam available --section system 2>/dev/null \
    | awk -v p="^${DEFAULT_OS}-${DEFAULT_OS_VERSION}-standard_" '$2 ~ p {print $2}' \
    | sort -V | tail -n1)
  [[ -n "$tpl" ]] || {
    msg_err "Kein Template ${DEFAULT_OS}-${DEFAULT_OS_VERSION}-standard verfügbar."
    exit 1
  }

  msg_info "Lade Template ${tpl}"
  pveam download local "$tpl" >/dev/null 2>&1 || true

  TEMPLATE_VOLID=$(pveam list local 2>/dev/null | awk '{print $1}' \
    | grep -F "$tpl" | head -n1 || true)
  [[ -n "$TEMPLATE_VOLID" ]] || {
    msg_err "Template ${tpl} wurde nicht in 'local' gefunden."
    exit 1
  }
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    [[ -n "$GATEWAY" ]] && net+=",gw=${GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CTID" "$TEMPLATE_VOLID"
    --hostname "$APP_SLUG"
    --cores "$CPU"
    --memory "$RAM"
    --swap "$SWAP"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "${APP_NAME} – ${REPO_URL}"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${SWAP} MB Swap, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}"
  msg_ok "Container ${CTID} erstellt und gestartet"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    pct status "$CTID" 2>/dev/null | grep -q running && break
    sleep 1
  done
  pct status "$CTID" 2>/dev/null | grep -q running || {
    msg_err "Container ${CTID} läuft nach 60 s nicht."
    exit 1
  }

  for ((i = 1; i <= 90; i++)); do
    CT_IP=$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  [[ -n "$CT_IP" ]] || {
    msg_err "Container ${CTID} hat keine IPv4-Adresse erhalten."
    pct exec "$CTID" -- ip addr || true
    exit 1
  }
  msg_ok "Container-IP: ${CT_IP}"
}

check_build_requirements() {
  [[ "$RAM" =~ ^[0-9]+$ && "$DISK" =~ ^[0-9]+$ && "$SWAP" =~ ^[0-9]+$ && "$CPU" =~ ^[0-9]+$ ]] || {
    msg_err "CPU, RAM, DISK und SWAP müssen numerisch sein."
    exit 1
  }
  ((RAM >= 32768)) || {
    msg_err "Der Rattle-Bootstrap benötigt mindestens 32768 MB RAM (gewählt: ${RAM})."
    exit 1
  }
  ((DISK >= 100)) || {
    msg_err "Der Rattle-Bootstrap benötigt mindestens 100 GB Disk (gewählt: ${DISK})."
    exit 1
  }
}

install_app() {
  CURRENT_STAGE="App-Installation"

  msg_info "Prüfe x86-64 und AVX2 im Container"
  pct exec "$CTID" -- bash -c '
    set -Eeuo pipefail
    [[ $(uname -m) == "x86_64" ]] || { echo "OpenTick benötigt x86-64." >&2; exit 1; }
    grep -qm1 avx2 /proc/cpuinfo || { echo "OpenTick/Rattle benötigt AVX2." >&2; exit 1; }
  '

  msg_info "Installiere Basis-Abhängigkeiten im Container"
  pct exec "$CTID" -- bash -c '
    set -Eeuo pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates git build-essential bash coreutils gcc
  '

  msg_info "Installiere Bazelisk ${BAZELISK_VERSION}"
  pct exec "$CTID" -- bash -c '
    set -Eeuo pipefail
    version=$1
    tmp=/tmp/bazelisk-linux-amd64
    url="https://github.com/bazelbuild/bazelisk/releases/download/${version}/bazelisk-linux-amd64"
    curl -fsSL "$url" -o "$tmp"
    curl -fsSL "${url}.sha256" -o "$tmp.sha256"
    read -r expected _ < "$tmp.sha256"
    echo "$expected  $tmp" | sha256sum -c -
    install -m 0755 "$tmp" /usr/local/bin/bazel
    rm -f "$tmp" "$tmp.sha256"
  ' bash "$BAZELISK_VERSION"

  msg_info "Installiere Rustup"
  pct exec "$CTID" -- bash -c '
    set -Eeuo pipefail
    curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain nightly --no-modify-path
  '

  msg_info "Klone OpenTick und Rattle"
  pct exec "$CTID" -- git clone --depth 1 --branch "$REPO_BRANCH" "$REPO_URL" "$INSTALL_DIR"
  pct exec "$CTID" -- git clone --depth 1 --branch "$RATTLE_BRANCH" "$RATTLE_REPO_URL" "$RATTLE_DIR"

  msg_info "Installiere Rust-Musl-Target für AnTT"
  pct exec "$CTID" -- bash -c '
    set -Eeuo pipefail
    source /root/.cargo/env
    cd /opt/rattle/antt
    rustup target add x86_64-unknown-linux-musl
  '

  msg_warn "Rattle-Bootstrap startet – je nach Hardware 4–6 Stunden."
  pct exec "$CTID" -- bash -c '
    set -Eeuo pipefail
    source /root/.cargo/env
    cd /opt/rattle/rattle
    if [[ ! -x build/rattle ]]; then
      ./bootstrap.sh
    fi
  '

  msg_info "Baue OpenTick"
  pct exec "$CTID" -- bash -c '
    set -Eeuo pipefail
    source /root/.cargo/env
    cd /opt/opentick
    bazel build //crates/server:opentick
    install -m 0755 bazel-bin/crates/server/opentick /usr/local/bin/opentick.new
    mv -f /usr/local/bin/opentick.new /usr/local/bin/opentick
  '
}

setup_service() {
  CURRENT_STAGE="systemd-Service"

  pct exec "$CTID" -- bash -c "useradd --system --user-group --home '$INSTALL_DIR' --shell /usr/sbin/nologin '$APP_SLUG' || true"

  cat <<EOF | pct exec "$CTID" -- tee /etc/opentick.env >/dev/null
OPENTICK_HOST=0.0.0.0
OPENTICK_PORT=${APP_PORT}
OPENTICK_TOKEN=${OPENTICK_TOKEN}
EOF
  pct exec "$CTID" -- chmod 600 /etc/opentick.env

  msg_info "Schreibe systemd-Unit ${SERVICE_NAME}.service"
  cat <<UNIT | pct exec "$CTID" -- tee "/etc/systemd/system/${SERVICE_NAME}.service" >/dev/null
[Unit]
Description=${APP_NAME}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_SLUG}
Group=${APP_SLUG}
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=/etc/opentick.env
ExecStart=/usr/local/bin/${APP_SLUG}
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true

[Install]
WantedBy=multi-user.target
UNIT

  pct exec "$CTID" -- systemctl daemon-reload
  pct exec "$CTID" -- systemctl enable "$SERVICE_NAME"
  msg_ok "Service aktiviert (Autostart)"
}

verify() {
  CURRENT_STAGE="Verifikation"
  local ok=1

  if pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME"; then
    msg_ok "Service ${SERVICE_NAME} ist aktiv"
  else
    msg_err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  if curl -fsS --max-time 10 "http://${CT_IP}:${APP_PORT}${HEALTH_PATH}" >/dev/null; then
    msg_ok "Web-UI antwortet unter http://${CT_IP}:${APP_PORT}${HEALTH_PATH}"
  else
    msg_err "Web-UI antwortet nicht auf Port ${APP_PORT}"
    ok=0
  fi

  if ((!ok)); then
    msg_info "---- Diagnose ----"
    pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l || true
    pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 50 --no-pager || true
    msg_err "Installation unvollständig – siehe Ausgabe oben."
    exit 1
  fi
}

summary() {
  printf '\n'
  msg_ok "${APP_NAME} wurde erfolgreich installiert."
  printf '  URL       : %shttp://%s:%s/%s\n' "$GN" "$CT_IP" "$APP_PORT" "$CL"
  printf '  Zugriff   : http://%s:%s/?token=<OPENTICK_TOKEN>\n' "$CT_IP" "$APP_PORT"
  printf '  Token     : OPENTICK_TOKEN in /etc/opentick.env im Container\n'
  printf '  Anzeigen  : pct exec %s -- grep OPENTICK_TOKEN /etc/opentick.env\n' "$CTID"
  printf '  Hostname  : %s\n' "$APP_SLUG"
  printf '  CTID      : %s\n' "$CTID"
  local storage_info="${STORAGE:-}"
  if [[ -z "$storage_info" ]]; then
    storage_info=$(pct config "$CTID" 2>/dev/null \
      | awk -F': ' '/^rootfs/ {split($2, a, ":"); print a[1]; exit}' || true)
  fi
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s MB Swap, %s GB Disk' "$CPU" "$RAM" "$SWAP" "$DISK"
  [[ -n "$storage_info" ]] && printf ' (%s)' "$storage_info"
  printf '\n'
  printf '  Update    : bash %s --update\n' "$0"
  printf '  Konsole   : pct enter %s\n' "$CTID"
}

update_script() {
  CURRENT_STAGE="Update"
  pct status "$CTID" &>/dev/null || {
    msg_err "Container ${CTID} existiert nicht."
    exit 1
  }
  pct status "$CTID" | grep -q running || pct start "$CTID"
  wait_for_container

  msg_info "Aktualisiere ${APP_NAME} aus ${REPO_URL} (${REPO_BRANCH})"
  pct exec "$CTID" -- bash -c "
    set -Eeuo pipefail
    source /root/.cargo/env
    [[ -x /opt/rattle/rattle/build/rattle ]] || { echo 'Rattle-Compiler fehlt; Installation prüfen.' >&2; exit 1; }
    cd '${INSTALL_DIR}'
    git fetch --depth 1 origin '${REPO_BRANCH}'
    git reset --hard 'origin/${REPO_BRANCH}'
    bazel build //crates/server:opentick
    install -m 0755 bazel-bin/crates/server/opentick /usr/local/bin/opentick.new
    mv -f /usr/local/bin/opentick.new /usr/local/bin/opentick
    systemctl restart '${SERVICE_NAME}'
  "
  verify
  msg_ok "Update abgeschlossen."
}

main() {
  require_root

  if [[ "$ACTION" == "update" ]]; then
    if [[ -z "$CTID" ]]; then
      if ((NON_INTERACTIVE)); then
        msg_err "Für --update muss CTID gesetzt sein."
        exit 1
      fi
      ask "Container-ID der bestehenden Installation" "" CTID
    fi
    update_script
    summary
    exit 0
  fi

  if [[ -z "$CTID" ]]; then
    CTID=$(next_free_id)
  fi

  if pct status "$CTID" &>/dev/null; then
    msg_warn "Container ${CTID} existiert bereits."
    if ask_yes_no "Update von ${APP_NAME} in ${CTID} durchführen?" y; then
      update_script
      summary
      exit 0
    fi
    msg_info "Kein Update gewünscht – beende."
    exit 0
  fi

  if ((!NON_INTERACTIVE)); then
    local input
    ask "Container-ID" "$CTID" input
    while ! validate_ctid "$input"; do
      ask "Container-ID" "$CTID" input
    done
    CTID="$input"

    ask "CPU-Kerne" "$CPU" CPU
    ask "RAM in MB" "$RAM" RAM
    ask "Disk in GB" "$DISK" DISK
    ask "Swap in MB" "$SWAP" SWAP

    if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
      UNPRIV=1
    else
      UNPRIV=0
      msg_warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
    fi

    ask "Statische IP (CIDR, leer = DHCP)" "$STATIC_IP" STATIC_IP
    if [[ -n "$STATIC_IP" ]]; then
      ask "Gateway" "$GATEWAY" GATEWAY
    fi
    ask "Root-Passwort für den Container (leer = keins setzen)" "$CT_PASSWORD" CT_PASSWORD
    ask "OpenTick-Token (leer = generieren)" "$OPENTICK_TOKEN" OPENTICK_TOKEN
  fi

  [[ -n "$OPENTICK_TOKEN" ]] || OPENTICK_TOKEN=$(openssl rand -hex 16)
  check_build_requirements
  select_storage
  select_template
  validate_ctid "$CTID" || exit 1
  create_container
  wait_for_container
  install_app
  setup_service
  pct exec "$CTID" -- systemctl start "$SERVICE_NAME"
  verify
  summary
}

main "$@"
