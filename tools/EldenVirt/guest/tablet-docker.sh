#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Installed as /Library/EldenDocker/docker. Only vm-start needs administrator access.
set -eu
umask 077
base=/Library/EldenDocker
die() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" -gt 0 ] || set -- vm-status
me=$(/usr/bin/id -u)
state=$base
if [ -x "$base/bin/elden-init" ]; then
    state=$base/instance
fi
if [ "$state" != "$base" ] && [ ! -e "$state" ] && [ ! -L "$state" ]; then
    case "$1" in
        vm-status) echo 'Docker VM is stopped. Use docker vm-start to initialize it.'; exit 0 ;;
        vm-start)
            if [ "$me" != 0 ]; then exec /usr/bin/sudo -- "$base/docker" vm-start; fi
            owner=${SUDO_UID:-0}
            case "$owner" in ''|*[!0-9]*|0) die 'Start Docker from a local administrator account.' ;; esac
            ;;
        *) die "Start Docker with $base/docker vm-start" ;;
    esac
else
    owner=$(/bin/cat "$state/account")
    case "$owner" in ''|*[!0-9]*) die 'Cannot identify the local Docker user.' ;; esac
fi
[ "$me" = "$owner" ] || [ "$me" = 0 ] || die 'This guest belongs to a different local account.'

if [ "$me" = 0 ] && [ "$1" != vm-start ]; then
    exec /usr/bin/sudo -n -H -u "#$owner" -- "$base/docker" "$@"
fi

# Keep all ordinary Docker commands in the caller's directory, including build contexts.
endpoint=
if [ -f "$base/endpoint" ]; then
    endpoint=$(/bin/cat "$base/endpoint")
    case "$endpoint" in /private/tmp/elden-virt-??????/ssh.sock) ;; *) die 'Unexpected guest socket path.' ;; esac
fi
if [ "$1" = vm-start ]; then
    if [ "$me" != 0 ]; then
        exec /usr/bin/sudo -- "$base/docker" vm-start
    fi
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    export PATH
    mkdir "$base/.starting" 2>/dev/null || die 'Startup already in progress. Check the VM before retrying.'
    trap 'rmdir "$base/.starting"' EXIT
    if pgrep -x erhai-virt >/dev/null; then
        [ -S "$endpoint" ] || die 'A VMM is already running. Check the console log.'
        echo 'Docker VM is already running.'
        exit 0
    fi
    sysctl -n machdep.erhai_boot_guard | grep -q '^healthy;' ||
        die 'Wait for the Y700 boot guard to report healthy (about 5 minutes after boot).'
    [ "$(sysctl -n hw.activecpu)" = 8 ] && [ "$(sysctl -n machdep.elden_esp_rw_lease)" = 0 ] ||
        die 'Check active CPUs and close the ESP write lease before running a guest.'
    if [ "$state" != "$base" ] && [ ! -d "$state" ]; then
        echo 'Preparing a private Docker disk and keys for this account...'
        "$base/bin/elden-init" "$owner"
    fi
    [ "$(/bin/cat "$state/account")" = "$owner" ] || die 'Docker owner changed during startup.'
    cd "$state/machine"
    rm -f "$base/endpoint"
    pid=$("$base/bin/spawn-guest" "$owner")
    i=0
    while [ "$i" -lt 120 ]; do
        kill -0 "$pid" 2>/dev/null || die "Guest exited. See $state/machine/console.log"
        if grep -aq '^ELDEN_DOCKER_READY' console.log && grep -aq '^ELDEN_VSOCK_READY' console.log; then
            sock=$(sed -nE 's|^ELDEN_SSH_SOCKET=(/private/tmp/elden-virt-[[:alnum:]]{6}/ssh.sock)$|\1|p' console.log)
            [ -S "$sock" ] && [ "$(stat -f%u "$sock")" = "$owner" ] ||
                die 'Private Docker socket is missing or has a different owner.'
            printf '%s\n' "$sock" >endpoint.new
            chmod 644 endpoint.new
            mv endpoint.new "$base/endpoint"
            echo 'Docker Engine ready (4 vCPUs, 2 GiB).'
            exit 0
        fi
        sleep 1
        i=$((i + 1))
    done
    die "Guest startup timed out. Inspect $state/machine/console.log before retrying."
fi

if [ ! -S "$endpoint" ]; then
    if [ "$1" = vm-status ]; then echo 'Docker VM is stopped.'; exit 0; fi
    die "Start Docker with $base/docker vm-start"
fi
export ELDEN_KEY="$state/client/id_ed25519" ELDEN_HOSTS="$state/client/known_hosts"
export DOCKER_CONFIG="$state/client/config"
case "$1" in
    vm-status)
        exec "$base/bin/elden-docker" "$endpoint" info --format 'Engine {{.ServerVersion}} {{.Architecture}}, {{.NCPU}} CPUs, {{.ContainersRunning}} running'
        ;;
    vm-stop)
        "$base/bin/elden-docker" "$endpoint" elden-poweroff || [ ! -S "$endpoint" ] ||
            die 'Guest shutdown request failed.'
        i=0
        while [ -S "$endpoint" ] && [ "$i" -lt 90 ]; do sleep 1; i=$((i + 1)); done
        [ ! -S "$endpoint" ] || die 'Guest shutdown timed out. Check the console log.'
        echo 'Docker VM stopped.'
        ;;
    *) exec "$base/bin/elden-docker" "$endpoint" "$@" ;;
esac
