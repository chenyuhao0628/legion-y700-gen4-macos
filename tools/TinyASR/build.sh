#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Fetch just the native library. Never include model weights in an app.
set -euo pipefail
cd "$(dirname "$0")"
rev=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
src="$PWD/build/$rev"
if [[ ! -f "$src/Cargo.toml" ]]; then
    mkdir -p build
    tmp=$(mktemp -d "$PWD/build/fetch.XXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    git init -q "$tmp"
    git -C "$tmp" remote add origin https://github.com/dkaraush/tinyasr.git
    git -C "$tmp" config remote.origin.promisor true
    git -C "$tmp" config remote.origin.partialclonefilter blob:none
    git -C "$tmp" fetch --depth=1 --filter=blob:none --no-tags origin "$rev"
    git -C "$tmp" checkout "$rev" -- Cargo.toml src include LICENSE
    mkdir -p "$src"
    cp -R "$tmp"/{src,include,LICENSE} "$src/"
    cp "$tmp/Cargo.toml" "$src/"
fi
lib="$src/target/aarch64-apple-darwin/release/libtinyasr.a"
if command -v cargo >/dev/null 2>&1; then
    cargo build --manifest-path "$src/Cargo.toml" --release --offline --features c-api --target aarch64-apple-darwin >&2
elif [[ -f "$lib" ]]; then
    echo "NOTE: cargo not found in PATH; reusing prebuilt $lib" >&2
else
    echo "ERROR: cargo not found in PATH and prebuilt $lib is missing. Install Rust (https://rustup.rs) or provide prebuilt libtinyasr.a." >&2
    exit 1
fi
printf '%s\n' "$src"
