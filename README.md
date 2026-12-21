# OpenTick Proxmox VE Installer

Installiert [OpenTick](https://github.com/RitOnchain/opentick) als LXC-Container auf Proxmox VE mit systemd-Service und Update-Modus.

## Anforderungen

- Proxmox-VE-Host mit x86-64 und AVX2
- Defaults: 12 vCPU, 32768 MB RAM, 100 GB Disk, 8192 MB Swap
- Mindestens 32 GB RAM und 100 GB Disk für den Rattle-Bootstrap
- Der Rattle-Compiler-Bootstrap kann 4–6 Stunden dauern
- OpenTick bietet derzeit keine fertigen Releases; der Installer baut OpenTick und Rattle aus dem Source

Rattle ist eine Research Preview und nicht auf Sicherheit geprüft. Vor einem Produktiv- oder Untrusted-Code-Einsatz die Warnhinweise im [Rattle-Repository](https://github.com/anthropics/rattle) lesen.

## Installation

Auf dem Proxmox-Host als root:

```bash
bash proxmox/opentick.sh
```

Nicht-interaktiv:

```bash
CTID=150 CPU=12 RAM=32768 DISK=100 SWAP=8192 \
STATIC_IP=192.168.1.50/24 GATEWAY=192.168.1.1 \
bash proxmox/opentick.sh --non-interactive
```

## Update

```bash
CTID=150 bash proxmox/opentick.sh --update
```

Der Update-Modus aktualisiert OpenTick und baut die Binary neu. Der Rattle-Compiler wird nicht automatisch aktualisiert.

## Zugriff

Die Web-UI läuft auf Port `8080`. Der generierte Access-Token liegt in `/etc/opentick.env` im Container:

```bash
pct exec 150 -- grep OPENTICK_TOKEN /etc/opentick.env
```

Danach OpenTick mit `http://CONTAINER_IP:8080/?token=DEIN_TOKEN` öffnen.

## Prüfung

```bash
bash tests/smoke.sh
```
