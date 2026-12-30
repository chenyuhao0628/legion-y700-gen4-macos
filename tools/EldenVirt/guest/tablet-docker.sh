#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Installed as /Library/EldenDocker/docker. Only host memory operations need administrator access.
set -eu
umask 077
base=/Library/EldenDocker
die() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" -gt 0 ] || set -- vm-status
# The factory symlink reaches this script directly, before a user has initialized a disk.
if [ "$#" -eq 1 ]; then
    case "$1" in
        --version|-v) exec "$base/bin/docker" --version ;;
        --help|-h)
            printf '%s\n' 'docker vm-start [--memory 1024|2048] (MiB, default 1024)' \
                'docker vm-reserve on|off|status (one launch, default off)' \
                'docker vm-status | docker vm-stop' ''
            exec "$base/bin/docker" --help
            ;;
    esac
fi
memory=1024
if [ "$1" = vm-start ] && [ "$#" -ne 1 ]; then
    usage='Usage: docker vm-start [--memory 1024|2048] (MiB)'
    [ "$#" -eq 3 ] && [ "$2" = --memory ] || die "$usage"
    case "$3" in 1024|2048) memory=$3 ;; *) die "$usage" ;; esac
fi
if [ "$1" = vm-reserve ]; then
    usage='Usage: docker vm-reserve on|off|status (one launch, 1024 MiB)'
    [ "$#" -eq 2 ] || die "$usage"
    case "$2" in on|off|status) ;; *) die "$usage" ;; esac
fi
me=$(/usr/bin/id -u)
state=$base
if [ -x "$base/bin/elden-init" ]; then
    state=$base/instance
fi
if [ "$state" != "$base" ] && [ ! -e "$state" ] && [ ! -L "$state" ]; then
    case "$1" in
        vm-status) echo 'Docker VM is stopped. Use docker vm-start to initialize it.'; exit 0 ;;
        vm-start|vm-reserve)
            if [ "$me" != 0 ]; then exec /usr/bin/sudo -- "$base/docker" "$@"; fi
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

if [ "$me" = 0 ] && [ "$1" != vm-start ] && [ "$1" != vm-reserve ]; then
    exec /usr/bin/sudo -n -H -u "#$owner" -- "$base/docker" "$@"
fi

# Keep all ordinary Docker commands in the caller's directory, including build contexts.
endpoint=
if [ -f "$base/endpoint" ]; then
    endpoint=$(/bin/cat "$base/endpoint")
    case "$endpoint" in /private/tmp/elden-virt-??????/ssh.sock) ;; *) die 'Unexpected guest socket path.' ;; esac
fi
if [ "$1" = vm-start ] || [ "$1" = vm-reserve ]; then
    if [ "$me" != 0 ]; then
        exec /usr/bin/sudo -- "$base/docker" "$@"
    fi
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    export PATH
    if [ "$1" = vm-reserve ] && [ "$2" != on ]; then
        exec "$base/bin/erhai-virt" --reserve "$2"
    fi
    mkdir "$base/.starting" 2>/dev/null || die 'Startup already in progress. Check the VM before retrying.'
    trap 'rmdir "$base/.starting"' EXIT
    if pgrep -x erhai-virt >/dev/null; then
        [ "$1" = vm-start ] || die 'A VMM is already running.'
        [ -S "$endpoint" ] || die 'A VMM is already running. Check the console log.'
        echo 'Docker VM is already running.'
        exit 0
    fi
    sysctl -n machdep.erhai_boot_guard | grep -q '^healthy;' ||
        die 'Wait for the Y700 boot guard to report healthy (about 5 minutes after boot).'
    [ "$(sysctl -n hw.activecpu)" = 8 ] && [ "$(sysctl -n machdep.elden_esp_rw_lease)" = 0 ] ||
        die 'Check active CPUs and close the ESP write lease before running a guest.'
    if [ "$1" = vm-reserve ]; then
        "$base/bin/erhai-virt" --reserve on
        exit 0
    fi
    if [ "$state" != "$base" ] && [ ! -d "$state" ]; then
        echo 'Preparing a private Docker disk and keys for this account...'
        "$base/bin/elden-init" "$owner"
    fi
    [ "$(/bin/cat "$state/account")" = "$owner" ] || die 'Docker owner changed during startup.'
    cd "$state/machine"
    rm -f "$base/endpoint"
    pid=$("$base/bin/spawn-guest" "$owner" "$memory")
    inspect="Inspect with sudo tail -n 40 $state/machine/console.log"
    i=0
    while [ "$i" -lt 120 ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            if grep -aEq '^(ELDEN_GUEST_MEMORY_UNAVAILABLE$|erhai-virt: guest memory: .*allocate memory)' console.log; then
                echo "Cannot allocate $memory MiB of guest RAM. The driver needs contiguous blocks." >&2
                if [ "$memory" = 2048 ]; then
                    echo 'Try docker vm-start --memory 1024.' >&2
                else
                    echo 'Close memory-heavy apps or try soon after a clean Y700 restart.' >&2
                fi
            elif grep -aq '^ELDEN_GUEST_RESERVATION_BUSY$' console.log; then
                echo 'Check docker vm-reserve status. Release unused RAM with docker vm-reserve off before a 2 GiB start.' >&2
            fi
            die "Guest exited. $inspect"
        fi
        if grep -aq '^ELDEN_DOCKER_READY' console.log && grep -aq '^ELDEN_VSOCK_READY' console.log; then
            sock=$(sed -nE 's|^ELDEN_SSH_SOCKET=(/private/tmp/elden-virt-[[:alnum:]]{6}/ssh.sock)$|\1|p' console.log)
            [ -S "$sock" ] && [ "$(stat -f%u "$sock")" = "$owner" ] ||
                die 'Private Docker socket is missing or has a different owner.'
            printf '%s\n' "$sock" >endpoint.new
            chmod 644 endpoint.new
            mv endpoint.new "$base/endpoint"
            echo "Docker Engine ready (4 vCPUs, $memory MiB)."
            exit 0
        fi
        sleep 1
        i=$((i + 1))
    done
    die "Guest startup timed out. $inspect before retrying."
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
