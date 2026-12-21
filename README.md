# OpenTradingTickServer · OpenTick Proxmox-Installer

Selbstgehostetes **OpenTick** – TradingView-Alternative mit Charts, 8 Indikatoren,
Zeichentools, Preis-Alerts, Bar-Replay, Depth of Market und Paper-Trading – als
schlanker **LXC-Container** auf Proxmox VE, installiert per **Einzeiler**.

Upstream: [`RitOnchain/opentick`](https://github.com/RitOnchain/opentick) (MIT).

> **Browser-App statt Rattle-Binary:** Der Installer liefert die **offizielle
> OpenTick-Web-App** (eine 130-KB-HTML-Datei mit eingebettetem JavaScript-Port der
> Rattle-Engine, exakt die Seite des offiziellen GitHub-Pages-Demos) per nginx aus.
> Das native Rattle-Binary lässt sich nicht sinnvoll in einem LXC bauen: Der
> Rattle-Compiler-Bootstrap braucht **32 GB RAM, 100 GB Disk und 4–6 Stunden**
> (danach 16 GB pro Build, x86-64 mit AVX2), und Upstream veröffentlicht keine
> fertigen Releases/Container-Images. Details unter [Warum nicht das native Binary?](#warum-nicht-das-native-binary).

## Installation (Proxmox-Host, root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)"
```

Das Script:

- wählt die **nächste freie CT-ID** (oder `--id N`), das passende **Storage**
  (Thin-Pool nur mit 25 %/min. 5 GB Reserve, sonst `dir`) und ein **Debian-13/12-Template
  für die Host-Architektur** (amd64/arm64),
- legt einen **unprivilegierten LXC** `opentick` an (1 vCPU, 512 MB RAM, 4 GB Disk,
  `onboot=1`, `nesting=1,keyctl=1`) und startet ihn,
- installiert im CT `nginx`, `python3`, `curl`, `tar`, lädt den aktuellen
  OpenTick-Quellstand von GitHub, **baut die Seite aus den Quellen**
  (`python3 tools/build_html.py`), arbeitet kleine **Mobile-Overrides** (≤ 900 px)
  ein und rollt sie nach `/var/www/opentick/index.html` aus,
- richtet `opentick.service` (nginx im Vordergrund, `Restart=always`) ein und
  verifiziert: Service aktiv · HTTP 200 im CT und vom Host · Seite enthält Canvas
  und Mobile-Override.

Am Ende gibt der Installer **URL, CT-ID, Ressourcen, Root-Passwort** und die
Update-/Status-/Deinstall-Befehle aus.

### Optionen

Alles hinter dem schließenden Anführungszeichen (mit `--` als Trenner):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)" -- --non-interactive --id 150
```

| Option | Wirkung | Default |
|---|---|---|
| `--id ID`, `--ctid ID` | Container-ID | nächste freie ID (`pvesh nextid`) |
| `--hostname NAME` | CT-Hostname | `opentick` |
| `--port PORT` | Web-UI-Port | `8080` (1024–65535) |
| `--cores N` | vCPUs | `1` |
| `--memory MB` | RAM | `512` |
| `--rootfs GB` | Disk | `4` (min. 4) |
| `--swap MB` | Swap | `512` |
| `--storage NAME` | rootfs-Storage | automatisch (Thin-Pool mit Reserve, sonst `dir`) |
| `--ip CIDR` / `--gateway GW` | statische IP statt DHCP | DHCP auf `vmbr0` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--password PW` | Root-Passwort des CT | automatisch generiert |
| `--privileged` / `--unprivileged` | Container-Typ | unprivileged |
| `--non-interactive` | keine Rückfragen, Defaults/Env verwenden | – |
| `--update` | Seite im bestehenden CT neu bauen/ausrollen | – |
| `--status` | CT, Service, HTTP-Check, Version anzeigen | – |
| `--uninstall` | CT stoppen und löschen (`--yes` überspringt Rückfrage) | – |
| `--debug` | `bash -x`-Trace | – |

Umgebungsvariablen: `CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY
STORAGE CT_PASSWORD PORT UPSTREAM_BRANCH UPSTREAM_TARBALL_URL`.

### Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| statische Seite + nginx (diese App) | 1 | 512 MB | 4 GB |

Der Container ist winzig: Die App ist **eine einzelne 130-KB-HTML-Datei**, es gibt
keinen App-Server, keine Datenbank und kein Node.js im CT.

## Was passiert nach dem Paste?

1. **Abfragen** (interaktiv): CT-ID, CPU, RAM, Disk, unprivileged, optional statische
   IP/Gateway, Root-Passwort. Mit `--non-interactive` entfallen die Fragen.
2. **Storage-/Template-Wahl**: `pvesm status` (Thin-Pool nur mit Reserve) und
   `pveam` (arch-bewusst, Debian 13 vor 12).
3. **Container**: `pct create … --unprivileged 1 --features nesting=1,keyctl=1
   --onboot 1 --start 1`, danach Start-, IP- und DNS-Prüfung (3× `getent`).
4. **Installation im CT**: Basis-Pakete, OpenTick-Tarball, `tools/build_html.py`,
   Mobile-Overrides, Ausrollen nach `/var/www/opentick`, nginx-Konfiguration
   (`/etc/opentick/nginx.conf`), `opentick.service`.
5. **Verifikation**: `systemctl is-active opentick` = `active`, HTTP 200 im CT und
   vom Host, Seite enthält `<canvas id="chart">` und den Mobile-Override.
6. **Zusammenfassung** mit `http://<CT-IP>:8080/`, Root-Passwort und Folge-Befehlen.

## Web-UI & Verhalten

- URL: `http://<CT-IP>:8080/` (nginx bindet auf `0.0.0.0:8080`; nur im LAN betreiben).
- **Daten:** Der Browser holt Live-Kurse, Orderbuch und Trades direkt von Binance
  (`data-api.binance.vision`, `wss://data-stream.binance.vision`, öffentlich, kein
  API-Key) und zeigt oben `LIVE · BINANCE DATA`. Ist Binance nicht erreichbar, zeigt
  die App `DEMO · SIMULATED DATA` mit simulierten Kursen. (Anders als das native
  Binary, das immer einen eingebauten Datengenerator nutzt.)
- **Paper-Trading:** 100.000 $ Spielkonto, Market/Limit/Stop/Stop-Limit, SL/TP,
  Teil-Schließungen, 10× Margin, 0,04 % Gebühren – alles im Browser.
- **Persistenz:** Zeichnungen, Einstellungen und das Paper-Konto liegen im
  **localStorage deines Browsers**, nicht im Container. Der Container ist zustandslos
  und kann jederzeit per `--update` neu gebaut werden.
- **Mobil:** Der Installer arbeitet einen kleinen CSS-Override (≤ 900 px) ein:
  kein horizontales Scrollen (320–430 px), Eingabefelder ≥ 16 px (kein iOS-Zoom),
  Touch-Ziele ≥ 40 px, Safe-Area-Abstände. Getestet mit Playwright über
  320/360/375/390/414/430 px und mehrere UI-Zustände (Menüs, Tabs, Order-Typen).

## Update / Status / Deinstall

```bash
# Update: holt den aktuellen Upstream-Stand, baut die Seite neu und rollt sie aus
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)" --update

# Status: CT, Service, HTTP-Check, Version/SHA
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)" --status

# Deinstall (fragt nach; --yes überspringt die Rückfrage)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)" --uninstall
```

## Warum nicht das native Binary?

OpenTick ist in Anthropics *Rattle* geschrieben. Ein nativer Build erfordert:

- **Rattle-Bootstrap**: `rustup`, Bazelisk, gcc, x86-64 **mit AVX2**; einmalig
  **4–6 Stunden und 32 GiB RAM**, danach **16 GiB RAM** pro Build,
- ein ca. **100 GB** großes Arbeitsverzeichnis; Upstream bietet **keine** Release-Binaries,
  Tags oder Container-Images an,
- Rattle ist laut Upstream eine *Research Preview*, nicht sicherheitsgeprüft.

Ein Proxmox-LXC mit 32 GB RAM wäre auf den meisten Heim-Hosts nicht lauffähig; auf dem
getesteten Host (4 Kerne, 7 GB RAM) ist der native Build ausgeschlossen. Die
Browser-App ist dagegen **das offizielle OpenTick-Produkt für Browser-Nutzung**:
dieselben Quellen (`web/terminal.src.html` + `web/engine.js`), CI-geprüft
(`tools/build_html.py`), 130 KB, 0 Abhängigkeiten.

## Repo-Aufbau

```
install/opentick.sh              Proxmox-Einzeiler (set -Eeuo pipefail + ERR-Trap)
deploy/opentick.service          systemd-Unit (nginx foreground, Restart=always)
deploy/nginx-opentick.conf       nginx-Referenzkonfiguration (Port 8080)
deploy/mobile-override.css       Mobile-CSS-Override (≤ 900 px), identisch im Installer
harness/run.sh                   Mock-Harness (unshare -rm, pct/qm/pveam/pvesm/curl-Mocks)
harness/ui_check.py              Playwright-Mobile-Check (320–430 px, Zustände)
```

## Sicherheit & Stolpersteine

- **Nur LAN:** Die Seite ist statisch und ohne Login erreichbar. Keine Secrets, keine
  Schreib-API, kein Server-State. Paper-Konto/Zeichnungen liegen nur im jeweiligen Browser.
- **Keine Cloud-Abhängigkeit des Containers:** Der CT selbst spricht nur beim
  Install/Update mit GitHub (`codeload.github.com`). Die Live-Kurse laufen im Browser
  des Nutzers zu Binance; ohne Binance-Zugang schaltet die App auf simulierte Daten um.
- **Upstream `main`:** Es gibt keine Upstream-Releases/Tags; der Installer baut aus
  `main` und prüft beim Build, dass die erwartete Seite entsteht (Canvas, Engine,
  `</style>`-Marker für den Mobile-Override). Ändert Upstream die Struktur, bricht
  der Build mit klarer Meldung ab, statt eine kaputte Seite auszurollen.
- **Storage-Reserve:** `local-lvm` (lvmthin) wird nur gewählt, wenn nach der Disk
  mindestens 25 % (min. 5 GB) frei bleiben; sonst wird ein `dir`-Storage mit genug
  Platz genommen oder vor `pct create` abgebrochen.
- **Kein `curl | bash` blind:** Der Einzeiler lädt `install/opentick.sh` von GitHub
  und führt es aus; das Script ist hier im Repo vollständig lesbar.
- Vorher **Backup/Snapshot** der bestehenden PVE-Konfiguration bzw. CTs/VMs machen.
- **Tests:** Mock-Harness deckt Hilfe/Validierung, Install, Storage-Formate
  (PVE-9-KiB, GiB-mit-%, Byte-alt), Template-Arch, DNS-Fallback, Spawn-/Create-Fehler,
  Verifikationsfehler, Update, Status und Uninstall ab: **174 Assertions, 0 FAIL**
  (`bash harness/run.sh`), `shellcheck -S warning` sauber, `bash -n` grün.

## Live-Test-Nachweis

**Real auf Proxmox VE 9.1.1 getestet (2026-12-21, ProxSmartHome 10.120.1.11):**

- **Frischer Install** über den veröffentlichten One-Liner
  (`raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh`,
  Commit `02223c9`, Raw-Hash identisch mit lokal) → **Exit 0**
- **CT 117 `opentick` @ `10.120.1.193:8080`**, `unprivileged: 1`, `onboot: 1`,
  `features: nesting=1,keyctl=1`, Storage `local` (rootfs 4 GB), 1 vCPU / 512 MB RAM
- Installer-Verifikation: `systemctl is-active opentick` = `active`; HTTP-Check
  `GET /` = `200` (im CT und vom Host), Seite enthält `<canvas id="chart">` und den
  Mobile-Override; Header `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`
- **Reboot-Test** (`pct reboot 117`): Service wieder `active`, HTTP `200`,
  IP unverändert `10.120.1.193`, `onboot: 1`
- **Update-Test** (`--update` über denselben One-Liner): **Exit 0**, Seite unverändert
  (`sha256 29bd3dd5e79c…`), Service + HTTP danach grün
- **Status-Test** (`--status`): Exit 0, Service aktiv, Version/SHA angezeigt
- **UI-Mobile-Check** (Playwright/Chromium gegen `http://10.120.1.193:8080`):
  9 Zustände × 6 Breiten (320/360/375/390/414/430 px) → **0 Probleme**
  (kein H-Scroll, Inputs ≥ 16 px, Touch-Ziele ≥ 40 px, keine JS-Fehler); Screenshots
  in `/tmp/ot-live-shots/`

## Credits & Lizenz

- [RitOnchain/opentick](https://github.com/RitOnchain/opentick) – OpenTick (MIT)
- Installer & Verpackung: MIT
