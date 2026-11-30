#!/usr/bin/env bash
set -euo pipefail

ARGUS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$PATH:/sbin:/usr/sbin"

for b in unshare ip nft socat; do
    if ! command -v "$b" >/dev/null 2>&1; then
        printf '[SKIPPED] Netlab integration skipped: missing %s\n' "$b"
        exit 0
    fi
done

if ! ns_err=$(unshare -U -n -r /bin/true 2>&1); then
    printf '[SKIPPED] Netlab integration skipped on unsupported kernel/sandbox: %s\n' "$ns_err"
    exit 0
fi

TMP_HOME=$(mktemp -d)
rmdir "$TMP_HOME"
export ARGUS_HOME="$TMP_HOME"
trap '"${ARGUS_ROOT}/bin/argus" stop >/dev/null 2>&1 || true; rm -rf "$TMP_HOME"' EXIT

"${ARGUS_ROOT}/bin/argus" init >/dev/null
"${ARGUS_ROOT}/bin/argus" netlab start
sleep 1
"${ARGUS_ROOT}/bin/argus" demo probe
"${ARGUS_ROOT}/bin/argus" netlab stop
printf '[PASS] Rootless netlab namespace, decoy probe, and clean shutdown verified\n'
