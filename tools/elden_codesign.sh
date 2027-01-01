#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Shared code-signing helper for Lenovo Legion Y700 Gen 4 (TB322FC / elden) macOS companion tools.
#
# Resolves a stable local code-signing identity ("Elden Local Code Signing") when available so
# macOS TCC.db csreq anchors to the local certificate rather than a volatile ad-hoc cdhash.
# Falls back cleanly to "-" (ad-hoc) on CI runners or machines without a keychain identity.

ELDEN_LOCAL_CERT_CN="${ELDEN_LOCAL_CERT_CN:-Elden Local Code Signing}"

elden_find_local_signing_id() {
  if [ -n "${ELDEN_CODESIGN_ID:-}" ]; then
    printf '%s\n' "$ELDEN_CODESIGN_ID"
    return 0
  fi
  if [ "$(uname -s)" != "Darwin" ] || ! command -v security >/dev/null 2>&1; then
    printf '%s\n' "-"
    return 0
  fi
  local sha
  sha="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -v cn="\"${ELDEN_LOCAL_CERT_CN}\"" '$0 ~ cn { print $2; exit }' || true)"
  if [ -n "$sha" ]; then
    printf '%s\n' "$sha"
  else
    printf '%s\n' "-"
  fi
}

# Create a 10-year self-signed local Code Signing certificate in the target user's login keychain
# (or system keychain when invoked as root without a user login keychain) if none exists yet.
elden_ensure_local_signing_cert() {
  if [ "$(uname -s)" != "Darwin" ]; then
    printf '%s\n' "-"
    return 0
  fi
  local existing
  existing="$(elden_find_local_signing_id)"
  if [ "$existing" != "-" ]; then
    printf '%s\n' "$existing"
    return 0
  fi
  if ! command -v openssl >/dev/null 2>&1 || ! command -v security >/dev/null 2>&1; then
    printf '%s\n' "-"
    return 0
  fi

  local tmp kc_path
  tmp="$(mktemp -d)"

  cat > "$tmp/ext.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = codesign_ext
prompt = no

[ dn ]
CN = ${ELDEN_LOCAL_CERT_CN}
O = Legion Y700 Gen 4 macOS Local

[ codesign_ext ]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

  if ! openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
      -days 3650 -config "$tmp/ext.cnf" >/dev/null 2>&1; then
    rm -rf "$tmp"
    printf '%s\n' "-"
    return 0
  fi

  local p12_pass="elden-local-sign"
  if ! openssl pkcs12 -export -legacy -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
      -out "$tmp/cert.p12" -passout "pass:${p12_pass}" >/dev/null 2>&1; then
    # OpenSSL 3 without -legacy fallback (LibreSSL / older OpenSSL)
    if ! openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
        -out "$tmp/cert.p12" -passout "pass:${p12_pass}" >/dev/null 2>&1; then
      rm -rf "$tmp"
      printf '%s\n' "-"
      return 0
    fi
  fi

  kc_path="${ELDEN_KEYCHAIN_PATH:-}"
  if [ -z "$kc_path" ]; then
    if [ "$(id -u)" -eq 0 ]; then
      kc_path="/Library/Keychains/System.keychain"
    else
      kc_path="$(security default-keychain -d user 2>/dev/null | tr -d ' "' || true)"
      [ -n "$kc_path" ] || kc_path="/Library/Keychains/System.keychain"
    fi
  fi

  security import "$tmp/cert.p12" -k "$kc_path" -P "$p12_pass" \
    -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 || true
  if [ "$kc_path" = "/Library/Keychains/System.keychain" ]; then
    security add-trusted-cert -d -r trustRoot -p codeSign -k "$kc_path" "$tmp/cert.pem" >/dev/null 2>&1 || true
  else
    security add-trusted-cert -r trustRoot -p codeSign -k "$kc_path" "$tmp/cert.pem" >/dev/null 2>&1 || true
  fi

  rm -rf "$tmp"
  elden_find_local_signing_id
}

# Seal-sign EldenStatus.app together with all embedded Contents/Helpers/* bare workers so macOS tccd
# inherits Accessibility/PostEvent grants from the parent host without breaking CodeResources.
elden_seal_sign_status_app() {
  local app_path="$1"
  local sign_id="${2:-}"
  [ -n "$sign_id" ] || sign_id="$(elden_find_local_signing_id)"
  [ -d "$app_path" ] || return 1

  if [ -d "$app_path/Contents/Helpers" ]; then
    local helper
    for helper in "$app_path"/Contents/Helpers/*; do
      [ -f "$helper" ] && [ -x "$helper" ] || continue
      codesign --force --sign "$sign_id" "$helper"
    done
  fi
  if [ -d "$app_path/Contents/Resources/BuiltinPlugins" ]; then
    local pbin
    while IFS= read -r -d '' pbin; do
      codesign --force --sign "$sign_id" "$pbin"
    done < <(find "$app_path/Contents/Resources/BuiltinPlugins" -type f -perm +111 -print0 2>/dev/null)
  fi
  if [ -d "$app_path/Contents/PlugIns/EldenPad.app" ]; then
    codesign --force --sign "$sign_id" "$app_path/Contents/PlugIns/EldenPad.app"
  fi
  codesign --force --sign "$sign_id" "$app_path"
}
