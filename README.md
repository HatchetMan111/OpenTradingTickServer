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

> **Symbolsuche (v1.1.0):** Über **🔍** im Terminal oder den Eintrag
> **„🔍 Anderes Symbol suchen …“** im Symbol-Menü sind alle **Binance-USDT-Paare**
> (Krypto) sowie **Aktien, ETFs und internationale Börsen** (z. B. Apple, SAP, DAX,
> SPY) auswählbar – mit Charts, Watchlist, Alerts und Paper-Trading wie bei den
> vier Standard-Symbolen. Krypto kommt direkt aus dem Browser zu Binance, Aktien/ETFs
> über den kleinen lokalen Proxy `opentick-api.service` (nginx-Pfad `/ot-api/`).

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
  OpenTick-Quellstand von GitHub, hängt die **Symbolsuche** (`app/enhance.js`) an die
  Engine, **baut die Seite aus den Quellen** (`python3 tools/build_html.py`), arbeitet
  die **Mobile-Overrides** (≤ 900 px) ein und rollt sie nach
  `/var/www/opentick/index.html` aus,
- legt den Systembenutzer `opentick` und den **Aktien-Proxy** `/opt/opentick/proxy.py`
  an, richtet `opentick-api.service` (Python, `127.0.0.1:8091`) sowie
  `opentick.service` (nginx im Vordergrund, `Restart=always`, `/ot-api/` → Proxy) ein,
- verifiziert: beide Services aktiv · HTTP 200 im CT und vom Host · Seite enthält
  Canvas, Mobile-Override und Symbolsuche · `/ot-api/health` = 200 · Beispiel-Kerzen
  für `AAPL` liefern Daten (Warnung, falls der Drittanbieter gerade nicht antwortet).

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
| `--update` | Seite + Proxy im bestehenden CT neu bauen/ausrollen | – |
| `--status` | CT, beide Services, HTTP-Check, Proxy-Health, Version anzeigen | – |
| `--uninstall` | CT stoppen und löschen (`--yes` überspringt Rückfrage) | – |
| `--debug` | `bash -x`-Trace | – |

Umgebungsvariablen: `CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY
STORAGE CT_PASSWORD PORT UPSTREAM_BRANCH UPSTREAM_TARBALL_URL`.

> **Hinweis Storage-Reserve:** Reicht der freie Platz nicht für die automatische
> Auswahl (z. B. `local` fast voll und `local-lvm` knapp unter 25 % Reserve), bricht
> der Installer **vor** `pct create` mit einer klaren Meldung ab. Dann bewusst
> `--storage NAME` setzen oder Platz schaffen.

### Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| statische Seite + nginx + Aktien-Proxy (Python) | 1 | 512 MB | 4 GB |

Der Container bleibt winzig: Die App ist **eine einzelne ~160-KB-HTML-Datei**, dazu
kommt ein kleiner Python-Stdlib-Proxy (`opentick-api`, wenige MB RSS). Kein Node.js,
keine Datenbank, kein App-Framework im CT.

## Was passiert nach dem Paste?

1. **Abfragen** (interaktiv): CT-ID, CPU, RAM, Disk, unprivileged, optional statische
   IP/Gateway, Root-Passwort. Mit `--non-interactive` entfallen die Fragen.
2. **Storage-/Template-Wahl**: `pvesm status` (Thin-Pool nur mit Reserve) und
   `pveam` (arch-bewusst, Debian 13 vor 12).
3. **Container**: `pct create … --unprivileged 1 --features nesting=1,keyctl=1
   --onboot 1 --start 1`, danach Start-, IP- und DNS-Prüfung (3× `getent`).
4. **Installation im CT**: Basis-Pakete, OpenTick-Tarball, Symbolsuche an die Engine
   anhängen, `tools/build_html.py`, Mobile-Overrides, Ausrollen nach
   `/var/www/opentick`, Proxy nach `/opt/opentick/proxy.py`, nginx-Konfiguration
   (`/etc/opentick/nginx.conf`), `opentick.service` + `opentick-api.service`.
5. **Verifikation**: `systemctl is-active opentick` und `opentick-api` = `active`,
   HTTP 200 im CT und vom Host, Seite enthält `<canvas id="chart">`, Mobile-Override
   und Symbolsuche, `/ot-api/health` = 200, Beispiel-Kerzen für `AAPL` (Warnung bei
   Upstream-Ausfall).
6. **Zusammenfassung** mit `http://<CT-IP>:8080/`, Root-Passwort und Folge-Befehlen.

## Web-UI & Verhalten

- URL: `http://<CT-IP>:8080/` (nginx bindet auf `0.0.0.0:8080`; nur im LAN betreiben).
- **Daten Krypto:** Der Browser holt Live-Kurse, Orderbuch und Trades direkt von Binance
  (`data-api.binance.vision`, `wss://data-stream.binance.vision`, öffentlich, kein
  API-Key) und zeigt oben `LIVE · BINANCE DATA`. Ist Binance nicht erreichbar, zeigt
  die App `DEMO · SIMULATED DATA` mit simulierten Kursen. (Anders als das native
  Binary, das immer einen eingebauten Datengenerator nutzt.)
- **Symbolsuche:** Button **🔍** in der Kopfzeile oder im Symbol-Menü
  **„🔍 Anderes Symbol suchen …“**. Das Suchfeld liefert Treffer aus zwei Quellen:
  - **Krypto:** alle Binance-USDT-Paare (Katalog aus `ticker/price`, ~800 Paare,
    im Browser geladen und 6 h gecacht). Exakte Treffer wie `DOGE` → `DOGEUSDT`
    stehen oben; Krypto läuft danach live über den Binance-WebSocket.
  - **Aktien, ETFs, internationale Börsen:** Suche über `stockanalysis.com` durch den
    lokalen Proxy `/ot-api/search` (z. B. `AAPL`, `SPY`, `SAP` → `ETR:SAP`).
    Der Proxy liefert außerdem Kerzen (`/ot-api/candles`) und Kurse (`/ot-api/quotes`).
  - Ausgewählte Symbole werden in `localStorage` gespeichert, erscheinen in der
    Watchlist und lassen sich im Such-Modal unter **„Meine Symbole“** mit **✕** wieder
    entfernen. Standard-Symbole (BTC/ETH/SOL/XRP) bleiben unberührt. Bei Aktien/ETFs
    zeigt die Kopfzeile `LIVE · STOCK DATA`, Kurse werden alle 10 s aktualisiert
    (Tab im Hintergrund pausiert).
- **Timeframes bei Aktien/ETFs:** `1m` = letzte Handels-Session (1-Min-Kerzen),
  `5m`/`15m`/`30m`/`1h`/`4h` = aus den 5-Min-Kerzen der letzten 5 Handelstage
  (höhere Zeitrahmen aggregiert), `1d` = Tageskerzen der letzten 5 Jahre, `1w` =
  daraus aggregierte Wochenkerzen. Für Aktien wird ein synthetisches Orderbuch
  angezeigt (echte Tiefe gibt es nur für Binance-Krypto); Paper-Orders funktionieren
  mit allen Symbolen.
- **Paper-Trading:** 100.000 $ Spielkonto, Market/Limit/Stop/Stop-Limit, SL/TP,
  Teil-Schließungen, 10× Margin, 0,04 % Gebühren – alles im Browser.
- **Persistenz:** Zeichnungen, Einstellungen, gespeicherte Symbole und das Paper-Konto
  liegen im **localStorage deines Browsers**, nicht im Container. Der Container ist
  zustandslos und kann jederzeit per `--update` neu gebaut werden.
- **Mobil:** Der Installer arbeitet einen kleinen CSS-Override (≤ 900 px) ein:
  kein horizontales Scrollen (320–430 px), Eingabefelder ≥ 16 px (kein iOS-Zoom),
  Touch-Ziele ≥ 40 px, Safe-Area-Abstände. Das Such-Modal ist ebenfalls für
  320–430 px gebaut. Getestet mit Playwright in 320/360/375/390/414/430 px und
  11 UI-Zuständen (Menüs, Tabs, Order-Typen, Such-Modal, Suchtreffer).

## Update / Status / Deinstall

```bash
# Update: holt den aktuellen Upstream-Stand, baut Seite + Proxy neu und rollt sie aus
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh)" --update

# Status: CT, beide Services, HTTP-Check, Proxy-Health, Version/SHA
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
install/opentick.sh              Proxmox-Einzeiler (set -Eeuo pipefail + ERR-Trap,
                                 bettet enhance.js + proxy.py + Units ein)
app/enhance.js                   Symbolsuche + dynamische Instrumente (wird an engine.js angehängt)
app/opentick-proxy.py            Daten-Proxy (Python-Stdlib, /ot-api: search/candles/quotes)
deploy/opentick.service          systemd-Unit (nginx foreground, Restart=always)
deploy/opentick-api.service      systemd-Unit (Proxy, User opentick, 127.0.0.1:8091)
deploy/nginx-opentick.conf       nginx-Referenzkonfiguration (Port 8080 + /ot-api/)
deploy/mobile-override.css       Mobile-CSS-Override (≤ 900 px), identisch im Installer
harness/run.sh                   Mock-Harness (unshare -rm, pct/qm/pveam/pvesm/curl-Mocks)
harness/ui_check.py              Playwright-Mobile-Check (320–430 px, 11 Zustände)
```

## Sicherheit & Stolpersteine

- **Nur LAN:** Die Seite ist statisch und ohne Login erreichbar. Keine Secrets, keine
  Schreib-API, kein Server-State. Paper-Konto/Zeichnungen liegen nur im jeweiligen Browser.
- **Proxy nur loopback:** `opentick-api` lauscht ausschließlich auf `127.0.0.1:8091`;
  nginx reicht `/ot-api/` same-origin durch. Der Dienst läuft als Systembenutzer
  `opentick` mit gehärteter systemd-Unit (`ProtectSystem=strict`, `NoNewPrivileges`,
  eingeschränkte Adressfamilien). Er spricht ausgehend nur mit `stockanalysis.com`
  (öffentliche, keyless Endpunkte) und cached Antworten kurz im Speicher.
- **Drittanbieter-Daten:** Die Aktien-/ETF-Daten kommen von `stockanalysis.com` ohne
  API-Key. Das ist praktisch (kein Konto, kein Key), aber nicht garantiert verfügbar;
  fällt die Quelle aus, zeigt die Suche eine Fehlermeldung, Krypto funktioniert weiter.
  Die Daten sind für Paper-Trading/Charts gedacht, nicht als Handelsgrundlage.
- **Keine Cloud-Abhängigkeit des Containers im Betrieb:** Der CT spricht nur beim
  Install/Update mit GitHub (`codeload.github.com`); im Betrieb proxyt er lediglich
  `/ot-api/*`. Die Binance-Kurse laufen direkt im Browser des Nutzers; ohne
  Binance-Zugang schaltet die App auf simulierte Daten um.
- **Upstream `main`:** Es gibt keine Upstream-Releases/Tags; der Installer baut aus
  `main` und prüft beim Build, dass die erwartete Seite entsteht (Canvas, Engine,
  Symbolsuche, `</style>`-Marker für den Mobile-Override). Ändert Upstream die
  Struktur, bricht der Build mit klarer Meldung ab, statt eine kaputte Seite auszurollen.
- **Storage-Reserve:** `local-lvm` (lvmthin) wird nur gewählt, wenn nach der Disk
  mindestens 25 % (min. 5 GB) frei bleiben; sonst wird ein `dir`-Storage mit genug
  Platz genommen oder vor `pct create` abgebrochen.
- **Kein `curl | bash` blind:** Der Einzeiler lädt `install/opentick.sh` von GitHub
  und führt es aus; das Script ist hier im Repo vollständig lesbar.
- Vorher **Backup/Snapshot** der bestehenden PVE-Konfiguration bzw. CTs/VMs machen.
- **Tests:** Mock-Harness deckt Hilfe/Validierung, Install, Storage-Formate
  (PVE-9-KiB, GiB-mit-%, Byte-alt), Template-Arch, DNS-Fallback, Spawn-/Create-Fehler,
  Verifikationsfehler inkl. Proxy-Service/Health/Upstream-Ausfall, Update, Status,
  Uninstall und Embed-Identität (`enhance.js`, `proxy.py`, Units) ab:
  **195 Assertions, 0 FAIL** (`bash harness/run.sh`), `shellcheck -S warning` sauber,
  `bash -n` grün, `node --check app/enhance.js` und `python ast.parse` grün.

## Live-Test-Nachweis

**Real auf Proxmox VE 9.1.1 getestet (2026-12-21, ProxSmartHome 10.120.1.11):**

Getestet wurde der **veröffentlichte One-Liner** von
`raw.githubusercontent.com/HatchetMan111/OpenTradingTickServer/main/install/opentick.sh`
(Commit `3869113`, Installer-sha256
`957d3c0969aea01e237c8fc933df316e6040c73f3703e11f112fcec9fc4dc4f9`, Raw-URL 200):

- **Update CT 117 (`opentick`, `10.120.1.193:8080`) von v1.0.0 auf v1.1.0:**
  `--update` → **Exit 0**, Seite `4642759c8559…` (165 KB), Proxy `31a4c17db192…`,
  Verifikation komplett grün (`opentick` + `opentick-api` active, `GET /` 200 im CT
  und vom Host, `/ot-api/health` 200, `AAPL`-Tageskerzen geliefert).
- **Browser-E2E gegen die Live-Instanz** (Playwright/Chromium, 390 px mobil):
  Start `BTCUSDT` (`LIVE · BINANCE DATA`) → Suche `apple` liefert `AAPL` oben →
  Auswahl lädt `AAPL` (`LIVE · STOCK DATA`, Kurs/Änderung, alle 8 Timeframes
  `1m`–`1w` mit Kerzen, 10-s-Kursabgleich aktualisiert den Kurs) → Suche `sap`
  liefert `ETR:SAP` (international, 1276 Tageskerzen) → Suche `doge` liefert
  `DOGEUSDT` oben (Binance live) → Suche `btc` wählt das vorhandene `BTCUSDT` ohne
  Duplikat → Watchlist enthält alle 7 Symbole → Such-Modal bei 320 px
  (`left 12 … right 308`, kein H-Scroll) → „Meine Symbole“ zeigt/entfernt Einträge
  (`ETR:SAP` entfernt) → **0 JS-Fehler**.
- **UI-Mobile-Check** (Playwright gegen `http://10.120.1.193:8080`):
  **11 Zustände × 6 Breiten** (320/360/375/390/414/430 px, inkl. Such-Modal und
  Suchtreffer) → **0 Probleme** (kein H-Scroll, Inputs ≥ 16 px, Touch-Ziele ≥ 40 px).
- **Reboot-Test CT 117** (`pct reboot 117`): beide Services wieder `active`, IP
  unverändert, HTTP 200, `/ot-api/health` 200, `AAPL`-Kerzen lieferbar.
- **Status-Test** (`--status`): Exit 0, beide Services aktiv, Web-UI 200,
  Symbolsuche-Health 200, Version/SHA angezeigt.
- **Frischer Install** über denselben One-Liner auf **CT 123 `opentick-test`
  @ `10.120.1.103:8080`** (`--non-interactive --id 123 --hostname opentick-test
  --storage local-lvm`, weil `local` nur 3,2 GB frei hatte und `local-lvm` mit
  38,6 GB knapp unter der 25-%-Reserve lag): **Exit 0**, beide Services aktiv,
  Verifikation inkl. `/ot-api/health` und `AAPL`-Kerzen grün; Browser-E2E
  (`AAPL`, `ETR:SAP`, `DOGEUSDT`, alle Timeframes, Watchlist, Modal 320 px) grün;
  **Reboot** → Services/HTTP/Proxy wieder grün; **`--uninstall --yes`** über den
  One-Liner löscht CT 123 sauber. CT 117 bleibt als Live-Instanz bestehen.

## Credits & Lizenz

- [RitOnchain/opentick](https://github.com/RitOnchain/opentick) – OpenTick (MIT)
- Installer & Verpackung: MIT
