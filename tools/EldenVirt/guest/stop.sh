#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
if [ -f /run/docker.pid ]; then
    pid=$(cat /run/docker.pid)
    kill -TERM "$pid" || true
    for i in $(seq 1 20); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
fi
sync
