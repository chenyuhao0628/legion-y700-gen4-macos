#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Register every installed App Store iOS-wrapper bundle with /dev/hakios_fp.
# Usage: elden-fairplay-register.sh <redwood_fpdec> <credential-file> [apps-root]
set -u
FPDEC="${1:-}"
CRED="${2:-}"
APPS_ROOT="${3:-/Applications}"
LOG=/var/log/elden-fairplay-register.log

if [ -z "$FPDEC" ] || [ -z "$CRED" ]; then
    echo "usage: $0 <redwood_fpdec> <credential-file> [apps-root]" >&2
    exit 2
fi
for _ in $(seq 1 180); do
    if [ -c /dev/hakios_fp ] && [ -x "$FPDEC" ] && [ -f "$CRED" ]; then
        break
    fi
    sleep 1
done
shopt -s nullglob
for BUNDLE in "$APPS_ROOT"/*.app/Wrapper/*.app; do
    printf '%s %s ' "$(date '+%Y-%m-%d %H:%M:%S')" "$BUNDLE" >> "$LOG"
    "$FPDEC" --bundle "$BUNDLE" --cred "$CRED" --kernel-register --json >> "$LOG" 2>&1
    echo >> "$LOG"
done
shopt -u nullglob
exit 0