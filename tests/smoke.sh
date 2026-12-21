#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "$0")/.."
bash -n proxmox/opentick.sh
bash proxmox/opentick.sh --help >/dev/null
