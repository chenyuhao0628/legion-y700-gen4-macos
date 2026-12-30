#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Both Installer hooks check the live driver and filesystem. Never invoke the VM,
# change the boot pair, or unpack a new guest over an existing installation.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
LC_ALL=C
export PATH LC_ALL
umask 022
root=
base="$root/Library/EldenDocker"
cli="$root/Library/EldenDockerCLI"
bin="$root/usr/local/bin"
command="$bin/docker"
seed="$(dirname "$0")/seed"

fail() { echo "EldenDocker: $*" >&2; exit 1; }
present() { [ -e "$1" ] || [ -L "$1" ]; }
trusted() {
    [ ! -L "$1" ] || fail "Unexpected symbolic link at $1"
    case "$(stat -f '%u:%Lp' "$1")" in
        0:[57][015][015]) ;;
        *) fail "Expected a root-owned, protected executable or directory at $1" ;;
    esac
}
directory() {
    [ -d "$1" ] || fail "Expected a directory at $1"
    trusted "$1"
}
executable() {
    [ -f "$1" ] && [ -x "$1" ] || fail "Missing executable $1"
    trusted "$1"
}

[ "$(id -u)" = 0 ] && [ "${3:-}" = / ] || fail 'Choose the running Y700 system volume.'
ioreg -p IODeviceTree -rn product -d1 -w0 | grep -Fq '"product-name" = <"Lenovo Legion Y700 Gen 4">' ||
    fail 'This package requires a Lenovo Legion Y700 Gen 4 (TB322FC).'
registry=$(ioreg -rc Sm8750Gunyah -d1 -w0)
abi=$(printf '%s\n' "$registry" | awk -F'"' '
    $2 == "EldenGunyahMode"  { modes++; mode = $4 }
    $2 == "EldenGunyahState" { states++; state = $4 }
    $2 == "EldenGunyahABI"   { abis++; abi = $4 }
    END {
        if (modes != 1 || states != 1 || abis != 1 || mode != "elden-gunyah-vm" ||
            state != "vm-enabled" || length(abi) != 40 || abi !~ /^elden-gh-abi-v1-[a-f0-9]+$/) exit 1
        print abi
    }') || fail 'A matching Gunyah VM driver must already be running (vm-enabled).'

directory "$root/Library"
directory "$root/usr"
for path in "$root/usr/local" "$bin" "$cli"; do
    if present "$path"; then directory "$path"; fi
done
if present "$cli/docker"; then
    executable "$cli/docker"
    grep -Fq 'EldenDocker CLI launcher' "$cli/docker" || fail "Conflicting file at $cli/docker"
fi
if present "$command"; then
    [ -L "$command" ] || fail "An existing docker command at $command will not be replaced."
    case "$(readlink "$command")" in
        "$base/docker"|"$cli/docker") ;;
        *) fail "Another docker command already owns $command." ;;
    esac
fi
if present "$base"; then
    directory "$base"
    directory "$base/bin"
    for tool in docker bin/docker bin/erhai-virt bin/spawn-guest bin/elden-docker; do
        executable "$base/$tool"
    done
    grep -aFq "$abi" "$base/bin/erhai-virt" || fail 'Installed VMM does not match the active driver.'
    if present "$base/bin/elden-init"; then
        executable "$base/bin/elden-init"
    else
        [ -f "$base/account" ] && [ ! -L "$base/account" ] || fail 'Incomplete manual deployment.'
    fi
else
    [ "$abi" = '@FACTORY_ABI@' ] && [ -d "$seed" ] ||
        fail 'No matching EldenDocker runtime. This package cannot update the boot pair.'
    for file in docker bin/docker bin/erhai-virt bin/spawn-guest bin/elden-docker bin/elden-init bin/crane; do
        [ -f "$seed/$file" ] && [ ! -L "$seed/$file" ] && [ -x "$seed/$file" ] ||
            fail "Missing runtime executable $file"
    done
    [ -s "$seed/guest.ext4.gz" ] && [ -s "$seed/Image" ] &&
        grep -aFq "$abi" "$seed/bin/erhai-virt" || fail 'Incomplete or incompatible runtime template.'
fi

case "${0##*/}" in
    preinstall) exit 0 ;;
    postinstall) ;;
    *) fail 'Use macOS Installer.' ;;
esac
executable "$cli/docker"
if ! present "$base"; then
    # Stage privately on the same Data volume, then publish the complete tree.
    stage=$(mktemp -d "$root/Library/.EldenDocker.XXXXXXXX")
    trap 'rm -rf "$stage"' EXIT
    cp -R "$seed" "$stage/runtime"
    chown -R root:wheel "$stage/runtime"
    chmod 755 "$stage/runtime" "$stage/runtime/bin"
    ! present "$base" || fail 'Runtime appeared during installation.'
    mv -n "$stage/runtime" "$base"
    [ ! -d "$stage/runtime" ] || fail 'Could not publish the runtime.'
    rmdir "$stage"
    trap - EXIT
fi
mkdir -p "$bin"
if ! present "$command"; then
    ln -s "$cli/docker" "$command"
elif [ -L "$command" ] && [ "$(readlink "$command")" = "$base/docker" ]; then
    # Only migrate the exact factory link. Never write through it.
    ln -sfn "$cli/docker" "$command"
fi
[ -L "$command" ] && [ "$(readlink "$command")" = "$cli/docker" ] ||
    fail 'Unable to publish /usr/local/bin/docker.'
echo 'EldenDocker CLI installed. Run docker vm-status in a new terminal.'
