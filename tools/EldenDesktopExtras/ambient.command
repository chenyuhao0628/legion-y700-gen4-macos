#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$HOME/Library/Application Support/EldenDesktopExtras"
echo "原彩调整仅在此窗口运行。按 Control+C 停止并尝试还原普通档强度。"
trap 'exit 0' INT TERM
trap '/bin/bash tone.sh restore' EXIT
while true; do
    /bin/bash tone.sh tick
    sleep 60
done
