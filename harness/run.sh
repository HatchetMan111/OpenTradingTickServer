#!/usr/bin/env bash
# =============================================================================
#  🧪 OpenTradingTickServer – Mock-Harness
#  Testet install/opentick.sh End-to-End gegen eine gemockte Proxmox-Umgebung
#  (unshare -rm → EUID 0, Fakebin mit pct/qm/pveam/pvesm/pvesh/curl/sleep-Mocks,
#  echte Coreutils per Symlink).
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="$REPO_ROOT/install/opentick.sh"
[[ -f "$INSTALLER" ]] || { echo "✘ Installer fehlt: $INSTALLER"; exit 1; }

WORK_DIR="$(mktemp -d /tmp/opentick-harness.XXXXXX)"
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $WORK_DIR)"; else rm -rf "$WORK_DIR"; fi
}
trap cleanup EXIT

STATE="$WORK_DIR/state"
HOSTBIN="$WORK_DIR/bin-host"
mkdir -p "$STATE" "$HOSTBIN"
export MOCK_STATE_DIR="$STATE"
export REPO_ROOT

PASS=0; FAIL=0; CUR=""; OUT=""; RC=0; CASE_DIR=""

pass() { PASS=$((PASS+1)); echo "  ✔ $CUR – $1"; return 0; }
fail() { FAIL=$((FAIL+1)); echo "  ✘ $CUR – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; return 0; }
t() { CUR="$1"; CASE_DIR=$(mktemp -d "$WORK_DIR/case.XXXXXX"); echo "→ $CUR"; }

# ── Echte Binaries in die Fakebin verlinken ─────────────────────────────────
realbin() { env -i /bin/sh -c "command -v $1" || { echo "✘ real binary fehlt: $1" >&2; exit 1; }; }
link_real() {
  local dest="$1"; shift
  local b
  for b in "$@"; do
    local p
    p="$(realbin "$b")"
    ln -sf "$p" "$dest/$b"
  done
}
link_real "$HOSTBIN" bash sh env awk sed grep cut head tail tr od mktemp tee openssl \
  seq cat mv cp rm mkdir chmod dirname basename sort uniq readlink date printf ls touch stat wc \
  sha256sum find tar python3 uname expr

# ── Mock-Binaries ───────────────────────────────────────────────────────────
cat > "$WORK_DIR/mock-sleep" <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
chmod +x "$WORK_DIR/mock-sleep"
ln -sf "$WORK_DIR/mock-sleep" "$HOSTBIN/sleep"

cat > "$WORK_DIR/mock-pct" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
mkdir -p "$STATE"
cmd="${1:-}"; shift || true
printf 'pct %s %s\n' "$cmd" "$*" >> "$STATE/calls.log"

list_name() { awk -v id="$1" '$1==id {print $NF; exit}' "$STATE/list.txt" 2>/dev/null || true; }
list_state() { awk -v id="$1" '$1==id {print $2; exit}' "$STATE/list.txt" 2>/dev/null || true; }

case "$cmd" in
  list)
    echo "VMID       Status     Lock         Name"
    echo "--------------------------------------------"
    cat "$STATE/list.txt" 2>/dev/null || true
    ;;
  status)
    id="${1:-}"
    st="$(list_state "$id")"
    if [[ -n "$st" ]]; then
      printf 'status: %s\n' "$st"
      exit 0
    fi
    exit 255
    ;;
  config)
    id="${1:-}"
    name="$(list_name "$id")"
    if [[ -z "$name" ]]; then exit 255; fi
    echo "hostname: ${name}"
    echo "unprivileged: 1"
    echo "onboot: 1"
    echo "rootfs: $(cat "$STATE/$id.rootfs" 2>/dev/null || echo local:4)"
    ;;
  create)
    id="${1:-}"; shift || true
    printf '%s\n' "$*" > "$STATE/$id.create"
    hostname=""; rootfs="local:4"
    args=("$@")
    for ((i = 0; i < ${#args[@]}; i++)); do
      case "${args[$i]}" in
        --hostname) hostname="${args[$((i + 1))]:-}" ;;
        --rootfs)   rootfs="${args[$((i + 1))]:-}" ;;
      esac
    done
    if [[ -f "$STATE/create_fail" ]]; then
      echo "mock: pct create absichtlich fehlgeschlagen" >&2
      exit 1
    fi
    if [[ -f "$STATE/create_partial" ]]; then
      echo "$id stopped $hostname" >> "$STATE/list.txt"
      echo "$rootfs" > "$STATE/$id.rootfs"
      echo "mock: create halb fertig (id belegt)" >&2
      exit 1
    fi
    if [[ -f "$STATE/spawn_fail" ]]; then
      echo "$id stopped $hostname" >> "$STATE/list.txt"
      echo "$rootfs" > "$STATE/$id.rootfs"
      echo "${MOCK_IP:-10.120.5.77}" > "$STATE/$id.ip"
      echo "sync_wait: Failed to spawn container" >&2
      exit 0
    fi
    rm -f "$STATE/$id.status" "$STATE/$id.version" "$STATE/$id.port" "$STATE/$id.service-active" "$STATE/$id.api-active"
    echo "$id running $hostname" >> "$STATE/list.txt"
    echo "${MOCK_IP:-10.120.5.77}" > "$STATE/$id.ip"
    echo "$rootfs" > "$STATE/$id.rootfs"
    ;;
  start)
    id="${1:-}"
    if [[ -f "$STATE/start_fail" ]]; then
      echo "mock: pct start fehlgeschlagen" >&2
      exit 1
    fi
    sed -i "s/^\($id\) stopped /\1 running /" "$STATE/list.txt" 2>/dev/null || true
    [[ -f "$STATE/$id.ip" ]] || echo "${MOCK_IP:-10.120.5.77}" > "$STATE/$id.ip"
    ;;
  stop)
    id="${1:-}"
    sed -i "s/^\($id\) running /\1 stopped /" "$STATE/list.txt" 2>/dev/null || true
    ;;
  destroy)
    id="${1:-}"
    if [[ -f "$STATE/destroy_fail" ]]; then exit 1; fi
    sed -i "/^$id /d" "$STATE/list.txt" 2>/dev/null || true
    rm -f "$STATE/$id.status" "$STATE/$id.ip" "$STATE/$id.create" "$STATE/$id.rootfs" \
          "$STATE/$id.version" "$STATE/$id.port" "$STATE/$id.service-active" "$STATE/$id.api-active"
    ;;
  push)
    src="${2:-}"; dst="${3:-}"
    mkdir -p "$STATE/pushed"
    cp "$src" "$STATE/pushed/$(basename "$dst")"
    printf '%s\n' "$dst" >> "$STATE/pushed/paths.log"
    ;;
  exec)
    id="${1:-}"; shift || true
    if [[ "${1:-}" == "--" ]]; then shift; fi
    st="$(list_state "$id")"
    if [[ -z "$st" ]]; then
      echo "mock: pct exec auf unbekanntem CT $id" >&2
      exit 255
    fi
    if [[ "$st" != "running" ]]; then
      echo "mock: pct exec auf gestopptem CT $id" >&2
      exit 255
    fi
    if [[ "${1:-}" == "env" ]]; then
      shift
      while [[ $# -gt 0 && "$1" == *=* ]]; do export "$1"; shift; done
    fi
    cmd2="${1:-}"; shift || true
    case "$cmd2" in
      hostname)
        if [[ -f "$STATE/no_ip" ]]; then exit 0; fi
        cat "$STATE/$id.ip" 2>/dev/null || echo "${MOCK_IP:-10.120.5.77}"
        ;;
      getent)
        if [[ -f "$STATE/dns_broken" && ! -f "$STATE/dns_fixed" ]]; then exit 2; fi
        exit 0
        ;;
      cat)
        target="${1:-}"
        case "$target" in
          *VERSION)
            if [[ -f "$STATE/$id.version" ]]; then cat "$STATE/$id.version"; else exit 1; fi
            ;;
          *PORT)
            if [[ -f "$STATE/$id.port" ]]; then cat "$STATE/$id.port"; else exit 1; fi
            ;;
          *) exit 1 ;;
        esac
        ;;
      curl)
        if [[ "$*" == *"/ot-api/health"* ]]; then
          if [[ -f "$STATE/api_fail" || -f "$STATE/health_fail" ]]; then
            if [[ "$*" == *"%{http_code}"* ]]; then echo -n "000"; else exit 7; fi
            exit 0
          fi
          if [[ "$*" == *"%{http_code}"* ]]; then echo -n "200"; else echo '{"ok": true, "service": "opentick-api"}'; fi
          exit 0
        fi
        if [[ "$*" == *"%{http_code}"* ]]; then
          if [[ -f "$STATE/health_fail" ]]; then echo -n "000"; else echo -n "200"; fi
          exit 0
        fi
        if [[ "$*" == *"%{content_type}"* ]]; then
          echo -n "text/html; charset=utf-8"
          exit 0
        fi
        if [[ -f "$STATE/no_page" ]]; then echo "<html>leer</html>"; exit 0; fi
        echo '<!doctype html><canvas id="chart"></canvas> OpenTick-Proxmox mobile override OpenTick-Proxmox enhancement otxSearchBtn /ot-api'
        ;;
      systemctl)
        sub="${1:-}"
        if [[ "$sub" == "is-active" ]]; then
          quiet=0
          want_api=0
          for a in "$@"; do
            [[ "$a" == "--quiet" ]] && quiet=1
            [[ "$a" == "opentick-api" || "$a" == "opentick-api.service" ]] && want_api=1
          done
          if [[ "$want_api" == "1" ]]; then
            if [[ -f "$STATE/$id.api-active" && ! -f "$STATE/api_service_fail" ]]; then
              [[ "$quiet" == "0" ]] && echo "active"
              exit 0
            fi
            [[ "$quiet" == "0" ]] && echo "inactive"
            exit 3
          fi
          if [[ -f "$STATE/$id.service-active" ]]; then
            [[ "$quiet" == "0" ]] && echo "active"
            exit 0
          fi
          [[ "$quiet" == "0" ]] && echo "inactive"
          exit 3
        fi
        echo "mock systemctl $*"
        ;;
      bash)
        script="${1:-}"
        if [[ "$script" == *setup-inner.sh* ]]; then
          if [[ ! -f "$STATE/pushed/opentick-setup-inner.sh" ]]; then
            echo "mock: setup-inner wurde nicht gepusht" >&2
            exit 1
          fi
          if [[ -f "$STATE/setup_fail" ]]; then
            echo "mock: setup-inner.sh fehlgeschlagen" >&2
            exit 1
          fi
          if [[ -f "$STATE/service_fail" ]]; then
            echo "mock: Service bleibt inaktiv" >&2
            exit 0
          fi
          printf '%s\n' "${PORT:-8080}" > "$STATE/$id.port"
          touch "$STATE/$id.service-active"
          if [[ -f "$STATE/api_service_fail" ]]; then
            rm -f "$STATE/$id.api-active"
          else
            touch "$STATE/$id.api-active"
          fi
          {
            echo "app=OpenTick"
            echo "installer=${INSTALLER_VERSION:-1.1.0}"
            echo "upstream=RitOnchain/opentick"
            echo "upstream_ref=${UPSTREAM_REF:-main}"
            echo "mode=${MODE:-install}"
            echo "built_at=2026-12-21T00:00:00Z"
            echo "sha256=$(cat "$STATE/page_sha" 2>/dev/null || echo 1111111111111111111111111111111111111111111111111111111111111111)"
            echo "proxy_sha256=$(cat "$STATE/proxy_sha" 2>/dev/null || echo 2222222222222222222222222222222222222222222222222222222222222222)"
          } > "$STATE/$id.version"
          echo "mock: setup-inner ausgefuehrt (MODE=${MODE:-?}, PORT=${PORT:-?}, TARBALL=${TARBALL_URL:-?})"
          exit 0
        fi
        exit 0
        ;;
      sh)
        script="${2:-}"
        if [[ "$script" == *nameserver* && "$script" == *resolv.conf* ]]; then
          touch "$STATE/dns_fixed"
          exit 0
        fi
        echo "mock sh"
        ;;
      ip)
        echo "mock ip addr"
        exit 0
        ;;
      journalctl)
        echo "mock journalctl: keine Fehler"
        exit 0
        ;;
      tail)
        exit 0
        ;;
      *)
        echo "mock pct exec($id): $cmd2 $*"
        ;;
    esac
    ;;
  *)
    echo "mock pct: $cmd $*"
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pct"
ln -sf "$WORK_DIR/mock-pct" "$HOSTBIN/pct"

cat > "$WORK_DIR/mock-qm" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
cmd="${1:-}"; shift || true
printf 'qm %s %s\n' "$cmd" "$*" >> "$STATE/calls.log"
case "$cmd" in
  status)
    id="${1:-}"
    if awk -v id="$id" '$1==id {found=1} END {exit !found}' "$STATE/qm-list.txt" 2>/dev/null; then
      echo "status: stopped"
      exit 0
    fi
    exit 255
    ;;
  list)
    echo "      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID"
    cat "$STATE/qm-list.txt" 2>/dev/null || true
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-qm"
ln -sf "$WORK_DIR/mock-qm" "$HOSTBIN/qm"

cat > "$WORK_DIR/mock-pveam" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pveam %s\n' "$*" >> "$STATE/calls.log"
case "${1:-}" in
  list)
    cat "$STATE/templates.list" 2>/dev/null || true
    ;;
  available)
    if [[ -f "$STATE/templates.avail" ]]; then
      while IFS= read -r tpl; do
        [[ -n "$tpl" ]] && printf 'system  %s\n' "$tpl"
      done < "$STATE/templates.avail"
    fi
    ;;
  update)
    exit 0
    ;;
  download)
    storage="${2:-local}"
    tpl="${3:-}"
    if [[ -n "$tpl" ]]; then echo "${storage}:vztmpl/${tpl} 123.45MB" >> "$STATE/templates.list"; fi
    ;;
esac
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pveam"
ln -sf "$WORK_DIR/mock-pveam" "$HOSTBIN/pveam"

cat > "$WORK_DIR/mock-pvesm" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pvesm %s\n' "$*" >> "$STATE/calls.log"
content="rootdir"
prev=""
for a in "$@"; do
  if [[ "$prev" == "--content" ]]; then content="$a"; fi
  prev="$a"
done
if [[ "${1:-}" == "status" ]]; then
  if [[ "$content" == "vztmpl" ]]; then
    if [[ -f "$STATE/storage_vztmpl.txt" ]]; then
      cat "$STATE/storage_vztmpl.txt"
    else
      echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
      echo "local             dir     active        71126168        56000856        11466560   78.73%"
    fi
  else
    if [[ -f "$STATE/storage_rootdir.txt" ]]; then
      cat "$STATE/storage_rootdir.txt"
    else
      echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
      echo "local             dir     active        71126168        56000856        11466560   78.73%"
      echo "local-lvm     lvmthin     active       165195776       130190791        35004984   78.81%"
    fi
  fi
fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pvesm"
ln -sf "$WORK_DIR/mock-pvesm" "$HOSTBIN/pvesm"

cat > "$WORK_DIR/mock-pvesh" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'pvesh %s\n' "$*" >> "$STATE/calls.log"
if [[ "$*" == *"nextid"* ]]; then printf '"%s"\n' "${MOCK_NEXTID:-200}"; fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-pvesh"
ln -sf "$WORK_DIR/mock-pvesh" "$HOSTBIN/pvesh"

cat > "$WORK_DIR/mock-curl" <<'MOCK'
#!/usr/bin/env bash
set -u
STATE="${MOCK_STATE_DIR:?}"
printf 'curl %s\n' "$*" >> "$STATE/calls.log"
out=""; fmt=""; url=""; prev=""
for a in "$@"; do
  case "$prev" in
    -o) out="$a" ;;
    -w) fmt="$a" ;;
  esac
  case "$a" in http*) url="$a" ;; esac
  prev="$a"
done
if [[ "$url" == *"/ot-api/health"* ]]; then
  if [[ -f "$STATE/host_curl_fail" || -f "$STATE/health_fail" || -f "$STATE/api_host_fail" ]]; then
    if [[ -n "$fmt" ]]; then echo -n "000"; else exit 7; fi
    exit 0
  fi
  if [[ -n "$out" && "$out" != "/dev/null" ]]; then
    printf '{"ok": true, "service": "opentick-api"}\n' > "$out"
  fi
  if [[ "$fmt" == *"%{http_code}"* ]]; then echo -n "200"; else echo '{"ok": true, "service": "opentick-api"}'; fi
  exit 0
fi
if [[ "$url" == *"/ot-api/candles"* ]]; then
  if [[ -f "$STATE/candles_fail" ]]; then
    if [[ -n "$out" && "$out" != "/dev/null" ]]; then printf '{"ok": false, "error": "Datenquelle HTTP 503"}\n' > "$out"; fi
    if [[ "$fmt" == *"%{http_code}"* ]]; then echo -n "502"; else echo '{"ok": false}'; fi
    exit 0
  fi
  if [[ -f "$STATE/host_curl_fail" || -f "$STATE/health_fail" ]]; then
    if [[ -n "$fmt" ]]; then echo -n "000"; else exit 7; fi
    exit 0
  fi
  if [[ -n "$out" && "$out" != "/dev/null" ]]; then
    printf '{"ok": true, "symbol": "AAPL", "tf": "1d", "candles": [{"t": 1, "o": 1, "h": 1, "l": 1, "c": 1, "v": 0}]}\n' > "$out"
  fi
  if [[ "$fmt" == *"%{http_code}"* ]]; then echo -n "200"; else echo '{"ok": true, "candles": []}'; fi
  exit 0
fi
if [[ -f "$STATE/host_curl_fail" || -f "$STATE/health_fail" ]]; then
  if [[ -n "$fmt" ]]; then echo -n "000"; else exit 7; fi
  exit 0
fi
if [[ "$fmt" == *"%{content_type}"* ]]; then
  echo -n "text/html; charset=utf-8"
  exit 0
fi
if [[ -n "$out" && "$out" != "/dev/null" ]]; then
  if [[ -f "$STATE/no_page" ]]; then
    echo "<html>kein opentick</html>" > "$out"
  else
    printf '<!doctype html><canvas id="chart"></canvas> OpenTick-Proxmox mobile override OpenTick-Proxmox enhancement otxSearchBtn /ot-api\n' > "$out"
  fi
fi
if [[ "$fmt" == *"%{http_code}"* ]]; then
  echo -n "200"
elif [[ -n "$url" && -z "$out" ]]; then
  echo "<html>ok</html>"
fi
exit 0
MOCK
chmod +x "$WORK_DIR/mock-curl"
ln -sf "$WORK_DIR/mock-curl" "$HOSTBIN/curl"

# Root simulieren (unshare -rm), PATH mit den Mocks voranstellen.
export PATH="$HOSTBIN:$PATH"
if [[ "$(id -u)" -ne 0 ]] && command -v unshare >/dev/null 2>&1 && unshare -rm true 2>/dev/null; then
  RUN_PREFIX=(unshare -rm bash "$INSTALLER")
else
  RUN_PREFIX=(bash "$INSTALLER")
fi

# ── Zustand & Assertions ────────────────────────────────────────────────────
reset_state() {
  rm -rf "$STATE"
  mkdir -p "$STATE/pushed"
  : > "$STATE/list.txt"
  : > "$STATE/qm-list.txt"
  : > "$STATE/calls.log"
  echo "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst 123.93MB" > "$STATE/templates.list"
  printf 'debian-13-standard_13.6-1_arm64.tar.zst\ndebian-12-standard_12.12-1_arm64.tar.zst\ndebian-12-standard_12.12-1_amd64.tar.zst\ndebian-13-standard_13.6-1_amd64.tar.zst\n' > "$STATE/templates.avail"
  cat > "$STATE/storage_rootdir.txt" <<'TXT'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        56000856        11466560   78.73%
local-lvm     lvmthin     active       165195776       130190791        35004984   78.81%
TXT
  cat > "$STATE/storage_vztmpl.txt" <<'TXT'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        56000856        11466560   78.73%
TXT
  echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" > "$STATE/page_sha"
}

seed_ct() { # <id> <state> <name> [port] [sha]
  local id="$1" st="$2" name="$3" port="${4:-8080}" sha="${5:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
  echo "$id $st $name" >> "$STATE/list.txt"
  echo "$port" > "$STATE/$id.port"
  echo "${MOCK_IP:-10.120.5.77}" > "$STATE/$id.ip"
  {
    echo "app=OpenTick"
    echo "installer=1.1.0"
    echo "upstream=RitOnchain/opentick"
    echo "upstream_ref=main"
    echo "mode=install"
    echo "built_at=2026-12-21T00:00:00Z"
    echo "sha256=${sha}"
    echo "proxy_sha256=2222222222222222222222222222222222222222222222222222222222222222"
  } > "$STATE/$id.version"
  if [[ "$st" == "running" ]]; then
    touch "$STATE/$id.service-active" "$STATE/$id.api-active"
  fi
}

run() {
  OUT="$CASE_DIR/out-$RANDOM.log"
  set +e
  "${RUN_PREFIX[@]}" "$@" >"$OUT" 2>&1 </dev/null
  RC=$?
  set -e
  return 0
}

# Echter Einzeiler-Aufruf: bash -c "$(cat installer)" -- <args>
run_oneliner() {
  OUT="$CASE_DIR/out-$RANDOM.log"
  set +e
  if [[ "${RUN_PREFIX[0]:-}" == "unshare" ]]; then
    unshare -rm bash -c "$(cat "$INSTALLER")" -- "$@" >"$OUT" 2>&1 </dev/null
  else
    bash -c "$(cat "$INSTALLER")" -- "$@" >"$OUT" 2>&1 </dev/null
  fi
  RC=$?
  set -e
  return 0
}

# $0-Fall (Option direkt hinter dem Script-String, ohne "--")
run_bashc_direct() {
  OUT="$CASE_DIR/out-$RANDOM.log"
  set +e
  if [[ "${RUN_PREFIX[0]:-}" == "unshare" ]]; then
    unshare -rm bash -c "$(cat "$INSTALLER")" "$@" >"$OUT" 2>&1 </dev/null
  else
    bash -c "$(cat "$INSTALLER")" "$@" >"$OUT" 2>&1 </dev/null
  fi
  RC=$?
  set -e
  return 0
}

assert_exit() {
  if [[ "$RC" == "$1" ]]; then pass "exit=$RC"; else fail "exit=$RC (erwartet $1)"; tail -15 "$OUT" | sed 's/^/        /'; fi
}
assert_nonzero() {
  if [[ "$RC" != "0" ]]; then pass "exit=$RC (≠0)"; else fail "exit=0 (Fehler erwartet)"; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$OUT" 2>/dev/null; then pass "Ausgabe enthält: $1"; else fail "Ausgabe enthält NICHT: $1"; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$OUT" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"; else pass "Ausgabe enthält nicht: $1"; fi
}
assert_calls() {
  local want="$1" needle="$2" got=0
  got=$(/bin/grep -cF -- "$needle" "$STATE/calls.log" 2>/dev/null || true)
  if (( got >= want )); then pass "Calls ≥${want}: ${needle} (ist ${got})"; else fail "Calls <${want}: ${needle} (ist ${got})"; fi
}
assert_no_calls() {
  local needle="$1" got=0
  got=$(/bin/grep -cF -- "$needle" "$STATE/calls.log" 2>/dev/null || true)
  if (( got == 0 )); then pass "keine Calls: ${needle}"; else fail "Calls vorhanden (sollte 0): ${needle} (ist ${got})"; fi
}
assert_state_contains() { # <file> <needle>
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"; else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "Datei: ${1#"$WORK_DIR"/}"; else fail "Datei fehlt: ${1#"$WORK_DIR"/}"; fi
}

# ══════════════════════════ A. Hilfe & Validierung ══════════════════════════
t "A1 --help"
reset_state
run --help
assert_exit 0
assert_out "OpenTick – Proxmox-VE-Installer"
assert_out "--update"
assert_out "--non-interactive"
assert_out "--status"
assert_out "--uninstall"

t "A2 ungültiger Port"
reset_state
run --port 80 --non-interactive
assert_nonzero
assert_out "Ungültiger Port"

t "A3 ungültige CT-ID"
reset_state
run --id abc --non-interactive
assert_nonzero
assert_out "muss numerisch"

t "A4 ungültige statische IP"
reset_state
run --ip 192.168.1.50 --non-interactive
assert_nonzero
assert_out "Ungültige statische IP"

t "A5 Gateway ohne IP"
reset_state
run --gateway 192.168.1.1 --non-interactive
assert_nonzero
assert_out "erfordert eine statische IP"

t "A6 unbekannte Option"
reset_state
run --gibtsnicht --non-interactive
assert_nonzero
assert_out "Unbekannte Option"

t "A7 Disk zu klein"
reset_state
run --rootfs 2 --non-interactive
assert_nonzero
assert_out "mindestens 4 GB"

t "A8 innerer Script-Syntaxcheck"
awk "/setup-inner.sh\" <<'INNEREOF'/{f=1;next} /^INNEREOF\$/{f=0} f" "$INSTALLER" > "$CASE_DIR/inner.sh"
if [[ -s "$CASE_DIR/inner.sh" ]] && bash -n "$CASE_DIR/inner.sh" 2>"$CASE_DIR/inner.err"; then
  pass "inner bash -n OK ($(wc -l < "$CASE_DIR/inner.sh") Zeilen)"
else
  fail "inner bash -n fehlgeschlagen" "$(cat "$CASE_DIR/inner.err" 2>/dev/null || echo 'Extraktion leer')"
fi

# ══════════════════════════ B. Installation ═════════════════════════════════
t "B1 Standard-Install (ID 250, DHCP, Port 8080)"
reset_state
run --non-interactive --id 250
assert_exit 0
assert_out "Storage automatisch gewählt: local ("
assert_out "Template (vorhanden): local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_out "systemctl is-active opentick → active"
assert_out "systemctl is-active opentick-api → active"
assert_out "Aktien-Proxy vom Host erreichbar: /ot-api/health (HTTP 200)"
assert_out "Datenquelle Aktien (Beispiel AAPL) liefert Kerzen"
assert_out "http://10.120.5.77:8080/"
assert_out "Root-PW"
assert_out "--update"
assert_out "https://github.com/HatchetMan111/OpenTradingTickServer"
assert_calls 1 "pct create 250 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
assert_calls 1 "--hostname opentick"
assert_calls 1 "--cores 1"
assert_calls 1 "--memory 512"
assert_calls 1 "--swap 512"
assert_calls 1 "--rootfs local:4"
assert_calls 1 "--unprivileged 1"
assert_calls 1 "--onboot 1"
assert_calls 1 "--start 1"
assert_calls 1 "--features nesting=1,keyctl=1"
assert_calls 1 "name=eth0,bridge=vmbr0,ip=dhcp"
assert_calls 1 "--nameserver 1.1.1.1 8.8.8.8"
assert_calls 1 "pct push 250"
assert_calls 1 "opentick-setup-inner.sh"
assert_calls 1 "MODE=install PORT=8080"
assert_state_contains "$STATE/250.create" "--hostname opentick"
assert_state_contains "$STATE/250.port" "8080"
assert_file "$STATE/250.service-active"
assert_file "$STATE/250.api-active"
assert_no_calls "pveam download"

t "B2 nächste freie ID via pvesh nextid"
reset_state
run --non-interactive
assert_exit 0
assert_out "Nächste freie CT-ID: 200"
assert_calls 1 "pct create 200 "

t "B3 belegte Fremd-ID wird nicht angefasst"
reset_state
seed_ct 250 running fremd
run --non-interactive --id 250
assert_nonzero
assert_out "bereits belegt"
assert_no_calls "pct create"
assert_no_calls "pct destroy"

t "B4 belegte ID durch VM (qm) -> find_free_id überspringt"
reset_state
echo "200 vmhalt  -     stopped    16G         -" >> "$STATE/qm-list.txt"
run --non-interactive
assert_exit 0
assert_out "Nächste freie CT-ID: 201"
assert_calls 1 "pct create 201 "

t "B5 existierender OpenTick-CT -> automatisch Update"
reset_state
seed_ct 205 running opentick
run --non-interactive
assert_exit 0
assert_out "existiert bereits – führe Update aus."
assert_no_calls "pct create"
assert_calls 1 "MODE=update PORT=8080"
assert_calls 1 "pct exec 205"

t "B6 vorhandenes Template: arm64-Datei wird ignoriert"
reset_state
echo "local:vztmpl/debian-13-standard_13.6-1_arm64.tar.zst 120.0MB" >> "$STATE/templates.list"
run --non-interactive --id 250
assert_exit 0
assert_out "debian-13-standard_13.6-1_amd64.tar.zst"
assert_no_out "vztmpl/debian-13-standard_13.6-1_arm64.tar.zst 123"
assert_calls 1 "pct create 250 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"

t "B7 Template fehlt -> Download wählt amd64 (nicht arm64)"
reset_state
: > "$STATE/templates.list"
printf 'debian-13-standard_13.7-1_arm64.tar.zst\ndebian-13-standard_13.6-1_amd64.tar.zst\n' > "$STATE/templates.avail"
run --non-interactive --id 250
assert_exit 0
assert_out "Lade Template debian-13-standard_13.6-1_amd64.tar.zst"
assert_calls 1 "pveam download local debian-13-standard_13.6-1_amd64.tar.zst"
assert_no_calls "pveam download local debian-13-standard_13.7-1_arm64.tar.zst"
assert_calls 1 "pct create 250 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"

t "B8 Thin-Pool mit genug Reserve wird bevorzugt (PVE-9-KiB-Format)"
reset_state
cat > "$STATE/storage_rootdir.txt" <<'TXT'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        56000856        11466560   78.73%
local-lvm     lvmthin     active       265195776        40000000       225195776   15.08%
TXT
run --non-interactive --id 250
assert_exit 0
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool"
assert_calls 1 "--rootfs local-lvm:4"

t "B9 Thin-Pool ohne Reserve -> dir-Storage, 25-%-Regel"
reset_state
run --non-interactive --id 250
assert_exit 0
assert_out "Storage automatisch gewählt: local ("
assert_out "Kein Thin-Pool mit genug Platz/Reserve"
assert_no_calls "--rootfs local-lvm"

t "B10 PVE-8-GiB-mit-%-Format wird korrekt geparst"
reset_state
cat > "$STATE/storage_rootdir.txt" <<'TXT'
Name             Type     Status           Total            Used       Available        %
local             dir     active          120.00 GiB       20.00 GiB    100.00 GiB    16.67%
local-lvm     lvmthin     active          500.00 GiB      100.00 GiB    400.00 GiB    20.00%
TXT
run --non-interactive --id 250
assert_exit 0
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool"
assert_no_out " 0.0 GB frei"

t "B11 altes Byte-Format wird korrekt geparst"
reset_state
cat > "$STATE/storage_rootdir.txt" <<'TXT'
Name             Type     Status           Total            Used       Available
local-lvm     lvmthin     active    536870912000     107374182400     429496729600
TXT
run --non-interactive --id 250
assert_exit 0
assert_out "Storage automatisch gewählt: local-lvm (Thin-Pool"

t "B12 expliziter Storage funktioniert / ungültiger bricht ab"
reset_state
run --non-interactive --id 250 --storage local
assert_exit 0
assert_out "Storage (explizit): local"
assert_calls 1 "--rootfs local:4"
reset_state
run --non-interactive --id 250 --storage gibtsnicht
assert_nonzero
assert_out "existiert nicht oder unterstützt kein rootdir"

t "B13 nirgends genug Platz -> Abbruch vor pct create"
reset_state
run --non-interactive --id 250 --rootfs 100
assert_nonzero
assert_out "Kein Storage hat genug freien Platz für 100 GB"
assert_no_calls "pct create"

t "B14 DNS kaputt -> Fallback-Nameserver werden geschrieben"
reset_state
touch "$STATE/dns_broken"
run --non-interactive --id 250
assert_exit 0
assert_out "DNS-Fallback aktiv"
assert_calls 1 "nameserver"
assert_file "$STATE/dns_fixed"

t "B15 Template-Arch-Spawn-Fehler -> klare Diagnose, kein inner"
reset_state
touch "$STATE/spawn_fail"
run --non-interactive --id 250
assert_nonzero
assert_out "läuft nach pct create nicht"
assert_out "Architektur"
assert_no_calls "pct push"

t "B16 pct create halbfertig -> destroy --purge aufräumen"
reset_state
touch "$STATE/create_partial"
run --non-interactive --id 250
assert_nonzero
assert_out "pct create 250 fehlgeschlagen"
assert_calls 1 "pct destroy 250 --purge"
if /bin/grep -q '^250 ' "$STATE/list.txt" 2>/dev/null; then fail "CT 250 noch in Liste"; else pass "CT 250 aus Liste entfernt"; fi

t "B17 inneres Setup schlägt fehl -> Fehlerkette + Diagnose"
reset_state
touch "$STATE/setup_fail"
run --non-interactive --id 250
assert_nonzero
assert_out "==================== FEHLER ===================="
assert_calls 1 "systemctl status opentick"

t "B18 Service inaktiv (Setup meldet ok) -> Verifikation scheitert"
reset_state
touch "$STATE/service_fail"
run --non-interactive --id 250
assert_nonzero
assert_out "ist nicht aktiv"

t "B19 Host-HTTP-Check schlägt fehl"
reset_state
touch "$STATE/host_curl_fail"
run --non-interactive --id 250
assert_nonzero
assert_out "vom Host nicht erreichbar"

t "B20 falsche Seite (kein Canvas/Mobile-Override)"
reset_state
touch "$STATE/no_page"
run --non-interactive --id 250
assert_nonzero
assert_out "nicht die erwartete OpenTick-Seite"

t "B21 statische IP + Gateway"
reset_state
run --non-interactive --id 250 --ip 192.168.1.50/24 --gateway 192.168.1.1
assert_exit 0
assert_calls 1 "name=eth0,bridge=vmbr0,ip=192.168.1.50/24,gw=192.168.1.1"
assert_out "http://192.168.1.50:8080/"

t "B22 eigener Port 9090"
reset_state
run --non-interactive --id 250 --port 9090
assert_exit 0
assert_calls 1 "MODE=install PORT=9090"
assert_calls 1 "http://10.120.5.77:9090/"
assert_state_contains "$STATE/250.port" "9090"

t "B23 Einzeiler-Form: bash -c ... -- --non-interactive --id 250"
reset_state
run_oneliner --non-interactive --id 250
assert_exit 0
assert_calls 1 "pct create 250 "

t "B24 Einzeiler-Form ohne Trenner: $0 bekommt Option (bash -c ... --update)"
reset_state
seed_ct 205 running opentick
run_bashc_direct --update
assert_exit 0
assert_calls 1 "MODE=update PORT=8080"

t "B25 unbekannter Hostname -> sauberer Fehler beim Update"
reset_state
seed_ct 205 running anderer
run --update --non-interactive
assert_nonzero
assert_out "Kein Container mit Hostname 'opentick'"

t "B26 Proxy-Service inaktiv -> Verifikation scheitert"
reset_state
touch "$STATE/api_service_fail"
run --non-interactive --id 250
assert_nonzero
assert_out "opentick-api (Aktien-Proxy) ist nicht aktiv"

t "B27 Proxy-Health vom Host nicht erreichbar -> Abbruch"
reset_state
touch "$STATE/api_host_fail"
run --non-interactive --id 250
assert_nonzero
assert_out "Aktien-Proxy nicht erreichbar"

t "B28 Aktien-Upstream down -> Warnung, Installation bleibt grün"
reset_state
touch "$STATE/candles_fail"
run --non-interactive --id 250
assert_exit 0
assert_out "Datenquelle Aktien (Beispiel AAPL) antwortet nicht"
assert_out "Proxy läuft, Upstream evtl. gerade nicht erreichbar"

# ══════════════════════════ C. Update ═══════════════════════════════════════
t "C1 Update vorhandener CT (unveränderte Seite)"
reset_state
seed_ct 205 running opentick
run --update --non-interactive
assert_exit 0
assert_calls 1 "MODE=update PORT=8080"
assert_no_calls "pct create"
assert_out "Seite unverändert (sha256 aaaaaaaaaaaa...)"
assert_out "systemctl is-active opentick → active"
assert_out "systemctl is-active opentick-api → active"
assert_out "Datenquelle Aktien (Beispiel AAPL) liefert Kerzen"

t "C2 Update mit neuer Seite -> neuer SHA"
reset_state
seed_ct 205 running opentick 8080
echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" > "$STATE/page_sha"
run --update --non-interactive
assert_exit 0
assert_out "Seite aktualisiert (aaaaaaaaaaaa... → bbbbbbbbbbbb...)"

t "C3 Update startet gestoppten CT"
reset_state
seed_ct 205 stopped opentick
run --update --non-interactive
assert_exit 0
assert_calls 1 "pct start 205"
assert_out "läuft nicht (Status: stopped) – starte ihn"
assert_calls 1 "MODE=update PORT=8080"

t "C4 Update mit expliziter ID"
reset_state
seed_ct 207 running opentick
run --update --non-interactive --id 207
assert_exit 0
assert_calls 1 "pct exec 207"

t "C5 Update mit nicht existenter ID"
reset_state
run --update --non-interactive --id 299
assert_nonzero
assert_out "existiert nicht"

t "C6 Update übernimmt gespeicherten Port"
reset_state
seed_ct 205 running opentick 9090
run --update --non-interactive
assert_exit 0
assert_calls 1 "MODE=update PORT=9090"
assert_out "http://10.120.5.77:9090/"

# ══════════════════════════ D. Status ═══════════════════════════════════════
t "D1 Status laufend"
reset_state
seed_ct 205 running opentick 8080
run --status
assert_exit 0
assert_out "Container : 205 (opentick) – running"
assert_out "Service   : opentick aktiv"
assert_out "Proxy     : opentick-api aktiv"
assert_out "Symbolsuche: http://10.120.5.77:8080/ot-api/health (HTTP 200)"
assert_out "http://10.120.5.77:8080/ (HTTP 200)"
assert_out "sha256=aaaaaaaa"

t "D2 Status gestoppt"
reset_state
seed_ct 205 stopped opentick
run --status
assert_exit 0
assert_out "Container : 205 (opentick) – stopped"
assert_out "läuft nicht"
assert_out "pct start 205"

t "D3 Status ohne CT"
reset_state
run --status
assert_exit 0
assert_out "Kein Container mit Hostname 'opentick' gefunden"

t "D4 Status mit nicht existenter ID"
reset_state
run --status --id 299
assert_exit 0
assert_out "Container 299 existiert nicht"

t "D5 Status Web-UI nicht erreichbar (HTTP 000)"
reset_state
seed_ct 205 running opentick
touch "$STATE/host_curl_fail"
run --status
assert_exit 0
assert_out "(HTTP 000)"

# ══════════════════════════ E. Deinstallation ═══════════════════════════════
t "E1 Uninstall ohne Bestätigung (nicht-interaktiv) -> nichts gelöscht"
reset_state
seed_ct 205 running opentick
run --uninstall
assert_nonzero
assert_out "Keine Bestätigung erhalten"
assert_no_calls "pct destroy"
assert_calls 0 "pct destroy 205 --purge"

t "E2 Uninstall --yes"
reset_state
seed_ct 205 running opentick
run --uninstall --yes
assert_exit 0
assert_calls 1 "pct stop 205"
assert_calls 1 "pct destroy 205 --purge"
assert_out "Container 205 gelöscht."
if /bin/grep -q '^205 ' "$STATE/list.txt" 2>/dev/null; then fail "CT 205 noch in Liste"; else pass "CT 205 aus Liste entfernt"; fi

t "E3 Uninstall ohne CT"
reset_state
run --uninstall --yes
assert_exit 0
assert_out "Kein Container mit Hostname 'opentick' gefunden – nichts zu tun."

t "E4 Uninstall mit fremdem Namen wird nicht angefasst"
reset_state
seed_ct 205 running anderer
run --uninstall --yes
assert_exit 0
assert_no_calls "pct destroy"

# ══════════════════════════ F. Repo-Konsistenz ═════════════════════════════
t "F1 deploy/mobile-override.css == Installer-CSS"
awk "/<<'CSSEOF'/{f=1;next} /^CSSEOF\$/{f=0} f" "$INSTALLER" > "$CASE_DIR/css.txt"
if diff -q "$CASE_DIR/css.txt" "$REPO_ROOT/deploy/mobile-override.css" >/dev/null 2>&1; then
  pass "CSS identisch"
else
  fail "CSS unterscheidet sich von deploy/mobile-override.css"
fi

t "F2 deploy/opentick.service == Installer-Unit"
awk '/cat > "\/etc\/systemd\/system\/\$\{SERVICE_NAME:-opentick\}\.service" <<UNIT/{f=1;next} /^UNIT$/{f=0} f' "$INSTALLER" > "$CASE_DIR/unit.txt"
if diff -q "$CASE_DIR/unit.txt" "$REPO_ROOT/deploy/opentick.service" >/dev/null 2>&1; then
  pass "systemd-Unit identisch"
else
  fail "systemd-Unit unterscheidet sich von deploy/opentick.service"
fi

t "F3 Installer-Script: keine Secrets / bash -n"
if bash -n "$INSTALLER"; then pass "bash -n OK"; else fail "bash -n fehlgeschlagen"; fi
if /bin/grep -qE 'ghp_|github_pat_|AAAA[A-Za-z0-9]{20}' "$INSTALLER"; then fail "Secret-Muster gefunden"; else pass "keine Secret-Muster"; fi

t "F4 app/enhance.js == Installer-Embed"
awk "/<<'ENHANCE_EOF'/{f=1;next} /^ENHANCE_EOF\$/{f=0} f" "$INSTALLER" > "$CASE_DIR/enhance.js"
if diff -q "$CASE_DIR/enhance.js" "$REPO_ROOT/app/enhance.js" >/dev/null 2>&1; then
  pass "enhance.js identisch"
else
  fail "enhance.js unterscheidet sich von app/enhance.js"
fi

t "F5 app/opentick-proxy.py == Installer-Embed"
awk "/<<'PROXY_EOF'/{f=1;next} /^PROXY_EOF\$/{f=0} f" "$INSTALLER" > "$CASE_DIR/proxy.py"
if diff -q "$CASE_DIR/proxy.py" "$REPO_ROOT/app/opentick-proxy.py" >/dev/null 2>&1; then
  pass "proxy.py identisch"
else
  fail "proxy.py unterscheidet sich von app/opentick-proxy.py"
fi

t "F6 deploy/opentick-api.service == Installer-Unit"
awk "/<<'APIUNIT_EOF'/{f=1;next} /^APIUNIT_EOF\$/{f=0} f" "$INSTALLER" > "$CASE_DIR/api-unit.txt"
if diff -q "$CASE_DIR/api-unit.txt" "$REPO_ROOT/deploy/opentick-api.service" >/dev/null 2>&1; then
  pass "API-Unit identisch"
else
  fail "API-Unit unterscheidet sich von deploy/opentick-api.service"
fi

t "F7 Syntax: enhance.js (node) + proxy.py (python ast)"
if command -v node >/dev/null 2>&1; then
  if node --check "$REPO_ROOT/app/enhance.js" 2>"$CASE_DIR/node.err"; then pass "node --check enhance.js OK"; else fail "node --check enhance.js fehlgeschlagen" "$(cat "$CASE_DIR/node.err")"; fi
else
  pass "node nicht verfügbar – JS-Syntaxcheck übersprungen"
fi
if python3 - "$REPO_ROOT/app/opentick-proxy.py" <<'PYCHK' 2>"$CASE_DIR/py.err"
import ast, sys
ast.parse(open(sys.argv[1], encoding="utf-8").read())
PYCHK
then pass "python ast.parse proxy.py OK"; else fail "python Syntaxfehler in proxy.py" "$(cat "$CASE_DIR/py.err")"; fi

t "F8 /ot-api-Proxy in nginx-Referenz + Installer"
if /bin/grep -qF 'proxy_pass http://127.0.0.1:8091;' "$REPO_ROOT/deploy/nginx-opentick.conf" \
   && /bin/grep -qF 'proxy_pass http://127.0.0.1:8091;' "$INSTALLER" \
   && /bin/grep -qF 'location /ot-api/' "$INSTALLER"; then
  pass "nginx /ot-api -> 127.0.0.1:8091 in beiden Dateien"
else
  fail "nginx /ot-api-Block fehlt oder weicht ab"
fi

# ── Abschluss ───────────────────────────────────────────────────────────────
echo
echo "════════════════════════════════════════════════════════════"
echo "  Harness-Ergebnis: ${PASS} PASS, ${FAIL} FAIL"
echo "════════════════════════════════════════════════════════════"
if (( FAIL > 0 )); then exit 1; fi
exit 0
