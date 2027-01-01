#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
script_dir="$(cd "$(dirname "$0")" && pwd)"
cd "$HOME/Library/Application Support/EldenDesktopExtras"
if [ "$(sw_vers -buildVersion)" != 26C62 ]; then echo "请核实系统版本"; exit 1; fi
exec /usr/bin/perl -MFcntl=:flock -e '
    open my $lock, ">>", ".lock" or die $!;
    alarm 10;
    flock($lock, LOCK_EX) or die $!;
    alarm 0;
    system("/usr/bin/osascript", "-l", "JavaScript", shift, shift);
    exit(($? & 127) ? 1 : $? >> 8);
' "$script_dir/tone.js" "$1"
