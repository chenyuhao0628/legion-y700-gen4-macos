#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Route 1 (Locked Bootloader / Verified Green) AVB v1.0 boot_a inspector, verifier & signer for TB322FC (elden).

Hard safety invariants enforced on sign (and verify by default):
  - Partition size MUST be exactly 100,663,296 bytes (96 MiB = LUN4:113318+24576).
  - Algorithm MUST be SHA256_RSA4096 (alg=2) with AOSP testkey SHA-1 2597c218aae470a130f61162feaae70afd97f011.
  - flags MUST equal 0 and footer rollback_index_location MUST equal 0 (chained by vbmeta parent location 3).
  - Default rollback_index is 0 (ZUXOS 1.5.10.096 baseline). Never sign a rollback_index higher than the device's
    stock reference boot_a. Use --match-reference-rollback to inherit a non-zero stock rollback_index (e.g. 1738713600
    on Android 16 ZUXOS 1.5.10.259/.358) only when the stock reference itself is AOSP testkey-signed.
  - Hash descriptor digest MUST match payload bytes, and boot properties MUST match reference stock boot.img.

Diagnostic behavior:
  - `inspect` and `verify` parse and display ALL metadata fields (including pubkey_sha1, signature validity,
    rollback_index, and boot props) instead of aborting early on the first mismatch, and print actionable hints.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import struct
import sys

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa

EXPECTED_PUBKEY_SHA1 = "2597c218aae470a130f61162feaae70afd97f011"
PARTITION_BYTES = 100663296  # 96 MiB (24576 * 4096)
EXPECTED_ROLLBACK_INDEX = 0
EXPECTED_FLAGS = 0
EXPECTED_LOCATION = 0
EXPECTED_ALG = 2  # AVB_ALGORITHM_TYPE_SHA256_RSA4096
BLOCK_SIZE = 4096
V4_HEADER_BYTES = 1584
TROUBLESHOOTING_REF = "docs/TROUBLESHOOTING.md#avb-rollback-index"
ERHAI_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xAFFF00000)
ERHAI_RAMOOPS_CONSOLE_U64 = struct.pack("<Q", 0xAFFFA0000)
ELDEN_RAMOOPS_BASE_U64 = struct.pack("<Q", 0xC2000000)
UEFI_SHIM_MARKER = b"UEFI SHIM armed"


def round_up(val: int, align: int) -> int:
    return ((val + align - 1) // align) * align


def check_elden_boot_shim_payload(payload: bytes) -> list[dict]:
    """Detect OnePlus erhai ramoops (0xAFFFA0000/0xAFFF00000) inside a UEFI shim boot image (Pitfall #71).

    Only inspects images carrying the UEFI shim (`UEFI SHIM armed` or `_FVH` in kernel payload),
    leaving stock Android kernels untouched.
    """
    if len(payload) < BLOCK_SIZE + 64 or payload[:8] != b"ANDROID!":
        return []
    k_sz = struct.unpack_from("<I", payload, 8)[0]
    if k_sz == 0 or BLOCK_SIZE + k_sz > len(payload):
        return []
    kernel = payload[BLOCK_SIZE : BLOCK_SIZE + k_sz]
    fvh_pos = kernel.find(b"_FVH")
    if UEFI_SHIM_MARKER not in kernel and fvh_pos < 0:
        return []
    shim = kernel[: max(0, fvh_pos - 40)] if fvh_pos >= 40 else kernel[: min(len(kernel), 32768)]
    if ERHAI_RAMOOPS_CONSOLE_U64 in shim or ERHAI_RAMOOPS_BASE_U64 in shim:
        return [
            _issue(
                "erhai_shim_ramoops_contamination",
                "UEFI esp-shim.bin embeds OnePlus erhai ramoops 0xAFFFA0000/0xAFFF00000 instead of TB322FC elden 0xC2000000 "
                "(causes PlatformSec BuildDynamicMemoryMap/MapDiagnosticMailbox system_reset boot loop with no UEFI text; Pitfall #71)",
                "Re-download the fixed elden-prebuilt-boot.tar.zst (or rebuild compile_esp_parts with ERHAI_BOARD=elden) "
                "so esp-shim.bin uses CONSOLE_BASE=0xC2000000 / CONSOLE_SIZE=0x200000, then re-pack and re-sign boot_a.",
            )
        ]
    if ELDEN_RAMOOPS_BASE_U64 not in shim:
        return [
            _issue(
                "elden_shim_ramoops_missing",
                "UEFI esp-shim.bin is missing TB322FC elden ramoops 0xC2000000 (Pitfall #71)",
                "Rebuild esp-shim.bin with ERHAI_BOARD=elden (CONSOLE_BASE=0xC2000000) or use the updated elden-prebuilt-boot.tar.zst.",
            )
        ]
    return []


def repack_v2_to_gki_v4(payload: bytes) -> tuple[bytes, bool]:
    """Convert an Android Boot Header v2 image (from upstream boot-build-kc.py) into TB322FC GKI v4.

    TB322FC locked-BL ABL requires GKI v4 (`header_version=4`, `header_size=1584`, `ramdisk_size=0`,
    zero embedded DTB — matching stock boot.img and verified boot-elden-esp-v0.14.0-signed.img).
    Returns `(normalized_payload, was_repacked)`.
    """
    if len(payload) < BLOCK_SIZE or payload[:8] != b"ANDROID!":
        return payload, False
    hv = struct.unpack_from("<I", payload, 40)[0]
    page_sz = struct.unpack_from("<I", payload, 36)[0]
    if hv != 2 or page_sz != BLOCK_SIZE:
        return payload, False
    k_sz = struct.unpack_from("<I", payload, 8)[0]
    if k_sz == 0 or BLOCK_SIZE + k_sz > len(payload):
        raise ValueError(f"Invalid Android v2 boot image kernel_size={k_sz} (total={len(payload)})")
    kernel = payload[BLOCK_SIZE : BLOCK_SIZE + k_sz]
    hdr = bytearray(BLOCK_SIZE)
    struct.pack_into(
        "<8sIIII16sI",
        hdr,
        0,
        b"ANDROID!",
        len(kernel),
        0,  # ramdisk_size
        0,  # os_version
        V4_HEADER_BYTES,
        b"\x00" * 16,
        4,  # header_version
    )
    pad = (-len(kernel)) % BLOCK_SIZE
    out_v4 = bytes(hdr) + kernel + (b"\x00" * pad)
    shim_issues = check_elden_boot_shim_payload(out_v4)
    if shim_issues:
        raise ValueError(shim_issues[0]["message"])
    return out_v4, True


def encode_avb_pubkey(pub: rsa.RSAPublicKey) -> bytes:
    nums = pub.public_numbers()
    n = nums.n
    e = nums.e
    if e != 65537 or n.bit_length() != 4096:
        raise ValueError(f"Expected RSA-4096 e=65537, got {n.bit_length()}-bit e={e}")
    n_bytes = n.to_bytes(512, "big")
    n0inv = (-pow(n, -1, 1 << 32)) & 0xFFFFFFFF
    rr = pow(1 << 4096, 2, n).to_bytes(512, "big")
    return struct.pack(">II", 4096, n0inv) + n_bytes + rr


def _issue(code: str, message: str, hint: str) -> dict:
    return {"code": code, "message": message, "hint": hint}


def inspect_avb_boot(
    path: Path,
    expected_rollback_index: int | None = EXPECTED_ROLLBACK_INDEX,
) -> dict:
    """Parse an Android boot_a AVB v1.0 image without early-exiting on policy mismatches.

    Always populates as much metadata as structurally readable (especially rollback_index,
    pubkey_sha1, pubkey_matches_aosp_testkey, signature_valid, payload_hash_valid, and props)
    and records every violation with an actionable troubleshooting hint in `issues`.
    """
    data = path.read_bytes()
    size = len(data)
    issues: list[dict] = []

    info: dict = {
        "path": str(path),
        "size": size,
        "sha256": hashlib.sha256(data).hexdigest(),
        "boot_header_version": None,
        "original_image_size": None,
        "vbmeta_offset": None,
        "vbmeta_size": None,
        "algorithm": None,
        "rollback_index": None,
        "flags": None,
        "location": None,
        "pubkey_sha1": None,
        "pubkey_matches_aosp_testkey": False,
        "signature_valid": False,
        "payload_hash_valid": False,
        "props": {},
        "boot_hash": None,
        "issues": issues,
        "passed": False,
    }

    if size >= 44 and data[:8] == b"ANDROID!":
        boot_hv = struct.unpack_from("<I", data, 40)[0]
        info["boot_header_version"] = boot_hv
        if boot_hv == 2:
            issues.append(_issue(
                "boot_header_v2_unsupported",
                "Android Boot Header v2 detected (TB322FC GKI v4 ABL requires header_version=4, header_size=1584, zero embedded DTB)",
                "Re-pack with `python3 scripts/elden-sign-boot.py sign` (now auto-converts v2 -> GKI v4) "
                "or `repack-v4` before flashing boot_a (Issue #8 / Pitfall #70).",
            ))
        issues.extend(check_elden_boot_shim_payload(data))

    if size != PARTITION_BYTES:
        issues.append(_issue(
            "partition_size_mismatch",
            f"Unexpected boot image size {size} (expected {PARTITION_BYTES})",
            "TB322FC boot_a is exactly 96 MiB (24576 x 4096B sectors on LUN4). "
            "Verify you dumped the full raw boot_a partition rather than a truncated or unpacked image.",
        ))

    if size < 64:
        issues.append(_issue(
            "image_too_small",
            f"Image is too small ({size} bytes) to hold an AVB footer",
            "Re-dump the full 96 MiB boot_a partition from the tablet via EDL/9008.",
        ))
        return info

    footer = data[-64:]
    if footer[:4] != b"AVBf":
        issues.append(_issue(
            "missing_avb_footer",
            "Missing AVBf footer",
            "This image does not have an Android Verified Boot (AVB) footer at the end of the 96 MiB partition. "
            "Locked-BL green boot requires a signed AVB boot_a image.",
        ))
        return info

    f_maj, f_min, orig_size, vb_off, vb_len = struct.unpack_from(">IIQQQ", footer, 4)
    info["original_image_size"] = orig_size
    info["vbmeta_offset"] = vb_off
    info["vbmeta_size"] = vb_len

    if (f_maj, f_min) != (1, 0):
        issues.append(_issue(
            "unsupported_footer_version",
            f"Unsupported footer version {f_maj}.{f_min}",
            "TB322FC ABL expects AVB footer v1.0.",
        ))
        return info

    if not (256 <= vb_len <= (1 << 20) and orig_size <= vb_off and vb_off + vb_len <= size - 64):
        issues.append(_issue(
            "invalid_footer_bounds",
            f"Invalid AVB footer bounds (orig={orig_size}, vb_off={vb_off}, vb_len={vb_len}, size={size})",
            "The AVB footer offsets point outside the image; the dump may be corrupted or truncated.",
        ))
        return info

    blob = data[vb_off : vb_off + vb_len]
    if blob[:4] != b"AVB0":
        issues.append(_issue(
            "missing_avb0_header",
            "Missing AVB0 header",
            "VBMeta block referenced by AVB footer does not start with 'AVB0'.",
        ))
        return info

    auth_sz, aux_sz = struct.unpack_from(">QQ", blob, 12)
    alg = struct.unpack_from(">I", blob, 28)[0]
    info["algorithm"] = alg
    if alg != EXPECTED_ALG:
        issues.append(_issue(
            "unexpected_algorithm",
            f"Algorithm {alg} != SHA256_RSA4096 (2)",
            "TB322FC Route 1 green-lock expects SHA256_RSA4096 (alg=2).",
        ))
    if 256 + auth_sz + aux_sz > len(blob):
        issues.append(_issue(
            "avb_block_overflow",
            "AVB auth/aux extends past metadata",
            "Corrupt AVB metadata block; re-dump boot_a and check transfer integrity.",
        ))
        return info

    auth = blob[256 : 256 + auth_sz]
    aux = blob[256 + auth_sz : 256 + auth_sz + aux_sz]
    h_off, h_len, s_off, s_len = struct.unpack_from(">QQQQ", blob, 32)
    pk_off, pk_len = struct.unpack_from(">QQ", blob, 64)
    desc_off, desc_len = struct.unpack_from(">QQ", blob, 96)
    rb = struct.unpack_from(">Q", blob, 112)[0]
    flags, loc = struct.unpack_from(">II", blob, 120)

    info["rollback_index"] = rb
    info["flags"] = flags
    info["location"] = loc

    stored_hash = auth[h_off : h_off + h_len]
    signature = auth[s_off : s_off + s_len]
    pk = aux[pk_off : pk_off + pk_len]
    pk_sha1 = hashlib.sha1(pk).hexdigest() if pk else ""
    pk_is_testkey = pk_sha1 == EXPECTED_PUBKEY_SHA1
    info["pubkey_sha1"] = pk_sha1
    info["pubkey_matches_aosp_testkey"] = pk_is_testkey

    if flags != EXPECTED_FLAGS:
        issues.append(_issue(
            "nonzero_avb_flags",
            f"Refusing non-zero AVB flags={flags}",
            "Locked-BL green boot requires flags=0 (do not disable verification/hashtree flags).",
        ))
    if loc != EXPECTED_LOCATION:
        issues.append(_issue(
            "nonzero_rollback_location",
            f"Refusing non-zero footer rollback_index_location={loc}",
            "TB322FC boot_a footer must keep rollback_index_location=0 (parent vbmeta chains boot at location 3).",
        ))

    if not pk_is_testkey:
        issues.append(_issue(
            "pubkey_mismatch",
            f"Public key SHA-1 {pk_sha1} != expected AOSP testkey {EXPECTED_PUBKEY_SHA1}",
            "This boot_a is NOT signed with the standard AOSP testkey (2597c218...). "
            "Check your vbmeta_a chain key or 9008 full-flash ZUXOS 1.5.10.096 (verified AOSP testkey green-lock baseline). "
            f"See {TROUBLESHOOTING_REF}.",
        ))

    if expected_rollback_index is not None and rb != expected_rollback_index:
        if pk_is_testkey and expected_rollback_index == 0 and rb > 0:
            rb_hint = (
                f"Good news: public key IS standard AOSP testkey ({EXPECTED_PUBKEY_SHA1[:12]}...), so locked-BL green boot is still viable! "
                f"Your stock ZUXOS (typically Android 16 1.5.10.259/.358+) sets rollback_index={rb}, while this repo's default baseline "
                f"(ZUXOS 1.5.10.096) uses 0. Two options: "
                f"(A) Recommended / zero code edits: 9008 full-flash official ZUXOS 1.5.10.096 (TB322FC Gen4 has no rollback-index downgrade block; "
                f"include matching GPT); OR "
                f"(B) Stay on your current ZUXOS: pass --expected-rollback-index {rb} to verify and --match-reference-rollback to sign "
                f"(never exceed your stock boot_a rollback_index), and sync any differing zap/vpu35 hashes. "
                f"See {TROUBLESHOOTING_REF}."
            )
        else:
            rb_hint = (
                f"Got rollback_index={rb}, expected {expected_rollback_index}. Never sign a boot_a with a rollback_index "
                f"higher than your tablet's stock boot_a. Check `inspect` output and see {TROUBLESHOOTING_REF}."
            )
        issues.append(_issue(
            "rollback_index_mismatch",
            f"REFUSING rollback_index={rb} (expected {expected_rollback_index} to protect rollback floor)",
            rb_hint,
        ))

    signed_payload = blob[:256] + aux
    calc_hash = hashlib.sha256(signed_payload).digest()
    if calc_hash != stored_hash:
        issues.append(_issue(
            "avb_header_hash_mismatch",
            "AVB header+aux SHA-256 mismatch",
            "VBMeta auth hash does not match header+aux bytes; the image may be corrupted or modified without re-signing.",
        ))

    if len(pk) == 1032 and struct.unpack_from(">I", pk, 0)[0] == 4096:
        try:
            pub = rsa.RSAPublicNumbers(65537, int.from_bytes(pk[8:520], "big")).public_key()
            pub.verify(signature, signed_payload, padding.PKCS1v15(), hashes.SHA256())
            info["signature_valid"] = True
        except Exception as exc:
            issues.append(_issue(
                "rsa_signature_invalid",
                f"AVB RSA-4096 signature verification failed: {exc}",
                "Embedded signature does not validate against the embedded public key.",
            ))
    else:
        issues.append(_issue(
            "invalid_pubkey_blob",
            f"Invalid RSA-4096 public key blob (len={len(pk)})",
            "Expected a 1032-byte AVB RSA-4096 public key structure.",
        ))

    desc = aux[desc_off : desc_off + desc_len]
    cur = 0
    props: dict[str, str] = {}
    hashes_map: dict[str, dict] = {}
    while cur + 16 <= len(desc):
        tag, flen = struct.unpack_from(">QQ", desc, cur)
        if flen % 8 != 0 or cur + 16 + flen > len(desc):
            issues.append(_issue(
                "corrupt_descriptor",
                f"Corrupt AVB descriptor at offset {cur} (tag={tag}, len={flen})",
                "Re-dump boot_a and verify file integrity.",
            ))
            break
        d = desc[cur : cur + 16 + flen]
        if tag == 0 and len(d) >= 32:
            kl, vl = struct.unpack_from(">QQ", d, 16)
            k = d[32 : 32 + kl].decode("ascii", "replace")
            v = d[32 + kl + 1 : 32 + kl + 1 + vl].decode("ascii", "replace")
            props[k] = v
        elif tag == 2 and len(d) >= 132:
            img_sz = struct.unpack_from(">Q", d, 16)[0]
            alg_name = d[24:56].rstrip(b"\0").decode("ascii", "replace")
            nl, sl, dl, _hflags = struct.unpack_from(">IIII", d, 56)
            pname = d[132 : 132 + nl].decode("ascii", "replace")
            salt = d[132 + nl : 132 + nl + sl]
            digest = d[132 + nl + sl : 132 + nl + sl + dl]
            if alg_name != "sha256" or dl != 32:
                issues.append(_issue(
                    "unsupported_hash_alg",
                    f"Unsupported hash descriptor alg={alg_name} (digest_len={dl})",
                    "Expected SHA-256 (32-byte) boot hash descriptor.",
                ))
            else:
                actual = hashlib.sha256(salt + data[:img_sz]).digest()
                valid = actual == digest
                if not valid:
                    issues.append(_issue(
                        "payload_hash_mismatch",
                        f"Payload hash mismatch for partition {pname}",
                        "boot payload bytes were modified without re-computing the AVB hash descriptor.",
                    ))
                hashes_map[pname] = {
                    "size": img_sz,
                    "salt": salt.hex(),
                    "digest": digest.hex(),
                    "valid": valid,
                }
        cur += 16 + flen

    info["props"] = props
    if "boot" not in hashes_map:
        issues.append(_issue(
            "missing_boot_hash_descriptor",
            "Missing boot hash descriptor",
            "AVB aux descriptors do not contain a 'boot' hash descriptor.",
        ))
    else:
        info["boot_hash"] = {
            "size": hashes_map["boot"]["size"],
            "salt": hashes_map["boot"]["salt"],
            "digest": hashes_map["boot"]["digest"],
        }
        info["payload_hash_valid"] = bool(hashes_map["boot"]["valid"])
        if hashes_map["boot"]["size"] != orig_size:
            issues.append(_issue(
                "orig_size_mismatch",
                f"Footer original_image_size ({orig_size}) != hash descriptor image_size ({hashes_map['boot']['size']})",
                "AVB footer and hash descriptor disagree on payload length.",
            ))

    info["passed"] = len(issues) == 0
    return info


def parse_avb_boot(path: Path, expected_rollback_index: int = EXPECTED_ROLLBACK_INDEX) -> dict:
    info = inspect_avb_boot(path, expected_rollback_index=expected_rollback_index)
    if not info["passed"]:
        summary = "; ".join(it["message"] for it in info["issues"])
        raise ValueError(summary)
    return info


def make_prop_desc(key: str, val: str) -> bytes:
    kb = key.encode("ascii")
    vb = val.encode("ascii")
    body = struct.pack(">QQ", len(kb), len(vb)) + kb + b"\0" + vb + b"\0"
    pad = (-len(body)) % 8
    body += b"\0" * pad
    return struct.pack(">QQ", 0, len(body)) + body


def make_hash_desc(pname: str, payload: bytes, salt: bytes) -> bytes:
    pb = pname.encode("ascii")
    digest = hashlib.sha256(salt + payload).digest()
    alg_field = b"sha256".ljust(32, b"\0")
    # Tag 2: image_size(Q), hash_algorithm(32s), partition_name_len(I), salt_len(I), digest_len(I), flags(I), reserved(60s)
    inner = struct.pack(">Q32sIIII60s", len(payload), alg_field, len(pb), len(salt), len(digest), 0, b"\0" * 60)
    body = inner + pb + salt + digest
    pad = (-len(body)) % 8
    body += b"\0" * pad
    return struct.pack(">QQ", 2, len(body)) + body


def sign_boot(
    raw_path: Path,
    out_path: Path,
    key_path: Path,
    ref_path: Path,
    match_reference_rollback: bool = False,
) -> dict:
    if match_reference_rollback:
        ref = inspect_avb_boot(ref_path, expected_rollback_index=None)
        if not ref["passed"]:
            summary = "; ".join(it["message"] for it in ref["issues"])
            raise ValueError(f"Reference stock boot_a failed AVB validation: {summary}")
        target_rb = int(ref["rollback_index"])
    else:
        ref = parse_avb_boot(ref_path, expected_rollback_index=EXPECTED_ROLLBACK_INDEX)
        target_rb = EXPECTED_ROLLBACK_INDEX

    priv = serialization.load_pem_private_key(key_path.read_bytes(), password=None)
    pk_blob = encode_avb_pubkey(priv.public_key())
    if hashlib.sha1(pk_blob).hexdigest() != EXPECTED_PUBKEY_SHA1:
        raise ValueError("Provided private key does NOT match expected AOSP testkey!")

    payload = raw_path.read_bytes()
    payload, repacked_v4 = repack_v2_to_gki_v4(payload)
    shim_issues = check_elden_boot_shim_payload(payload)
    if shim_issues:
        raise ValueError(shim_issues[0]["message"])
    orig_size = len(payload)
    vb_off = round_up(orig_size, BLOCK_SIZE)

    salt = hashlib.sha256(b"elden-boot-salt:" + payload[:4096] + struct.pack(">Q", orig_size)).digest()
    desc_blob = make_hash_desc("boot", payload, salt)
    for k, v in ref["props"].items():
        desc_blob += make_prop_desc(k, v)

    aux_raw = desc_blob + pk_blob
    aux_sz = round_up(len(aux_raw), 64)
    aux = aux_raw.ljust(aux_sz, b"\0")
    desc_off, desc_len = 0, len(desc_blob)
    pk_off, pk_len = len(desc_blob), len(pk_blob)

    h_off, h_len = 0, 32
    s_off, s_len = 32, 512
    auth_sz = round_up(32 + 512, 64)

    release = b"avbtool 1.3.0".ljust(48, b"\0")
    header = struct.pack(
        ">4sIIQQIQQQQQQQQQQQII48s80s",
        b"AVB0", 1, 0,
        auth_sz, aux_sz, EXPECTED_ALG,
        h_off, h_len, s_off, s_len,
        pk_off, pk_len, 0, 0,
        desc_off, desc_len,
        target_rb, EXPECTED_FLAGS, EXPECTED_LOCATION,
        release, b"\0" * 80,
    )
    assert len(header) == 256
    signed_payload = header + aux
    h_digest = hashlib.sha256(signed_payload).digest()
    sig = priv.sign(signed_payload, padding.PKCS1v15(), hashes.SHA256())
    auth = (h_digest + sig).ljust(auth_sz, b"\0")
    vbmeta_blob = header + auth + aux
    vb_len = len(vbmeta_blob)

    if vb_off + vb_len + 64 > PARTITION_BYTES:
        raise ValueError(f"Payload too large ({orig_size} B) to fit in 96 MiB boot_a with AVB footer")

    footer = struct.pack(
        ">4sIIQQQ28s",
        b"AVBf", 1, 0, orig_size, vb_off, vb_len, b"\0" * 28,
    )
    assert len(footer) == 64

    out = bytearray(PARTITION_BYTES)
    out[:orig_size] = payload
    out[vb_off : vb_off + vb_len] = vbmeta_blob
    out[-64:] = footer
    out_path.write_bytes(out)

    # Mandatory self-verification (rollback_index MUST match reference exactly)
    verified = parse_avb_boot(out_path, expected_rollback_index=target_rb)
    if verified["props"] != ref["props"]:
        raise ValueError("Signed image props mismatch reference stock boot.img")
    return verified


def _print_diagnostics(info: dict) -> None:
    for it in info.get("issues", []):
        print(f"FAIL [{it['code']}]: {it['message']}", file=sys.stderr)
        if it.get("hint"):
            print(f"  Hint: {it['hint']}", file=sys.stderr)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    i = sub.add_parser("inspect", help="Read-only full AVB inspection (never aborts early on rollback/key mismatch)")
    i.add_argument("image", type=Path)

    v = sub.add_parser("verify", help="Verify a 96 MiB signed boot_a image and show full diagnostics + hints")
    v.add_argument("image", type=Path)
    v.add_argument("--reference", type=Path, help="Optional stock boot.img to enforce identical props")
    v.add_argument(
        "--expected-rollback-index",
        type=int,
        default=EXPECTED_ROLLBACK_INDEX,
        help="Expected AVB rollback_index (default: 0 for ZUXOS 1.5.10.096; pass stock value e.g. 1738713600 on Android 16)",
    )
    v.add_argument(
        "--match-reference-rollback",
        action="store_true",
        help="When --reference is supplied, expect rollback_index to match --reference instead of 0",
    )

    s = sub.add_parser("sign", help="Sign a raw Android boot image for Route 1 locked BL (auto-converts v2 -> GKI v4)")
    s.add_argument("--input", type=Path, required=True)
    s.add_argument("--output", type=Path, required=True)
    s.add_argument("--key", type=Path, required=True)
    s.add_argument("--reference", type=Path, required=True)
    s.add_argument(
        "--match-reference-rollback",
        action="store_true",
        help="Inherit stock rollback_index from --reference (e.g. 1738713600 on Android 16) instead of requiring 0",
    )

    rv4 = sub.add_parser("repack-v4", help="Convert an Android Boot Header v2 raw boot image to TB322FC GKI v4 (no embedded DTB)")
    rv4.add_argument("--input", type=Path, required=True)
    rv4.add_argument("--output", type=Path, required=True)

    args = ap.parse_args()
    try:
        if args.cmd == "repack-v4":
            raw_bytes = args.input.read_bytes()
            v4_bytes, changed = repack_v2_to_gki_v4(raw_bytes)
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_bytes(v4_bytes)
            hv = struct.unpack_from("<I", v4_bytes, 40)[0] if len(v4_bytes) >= 44 and v4_bytes[:8] == b"ANDROID!" else None
            print(json.dumps({
                "input": str(args.input),
                "output": str(args.output),
                "repacked_from_v2": changed,
                "boot_header_version": hv,
                "size": len(v4_bytes),
                "sha256": hashlib.sha256(v4_bytes).hexdigest(),
            }, indent=2))
            return 0

        if args.cmd == "inspect":
            info = inspect_avb_boot(args.image, expected_rollback_index=EXPECTED_ROLLBACK_INDEX)
            print(json.dumps(info, indent=2))
            if info["issues"]:
                _print_diagnostics(info)
            return 0

        if args.cmd == "verify":
            exp_rb = args.expected_rollback_index
            ref_info = None
            if args.reference:
                ref_info = inspect_avb_boot(
                    args.reference,
                    expected_rollback_index=None if args.match_reference_rollback else exp_rb,
                )
                if not ref_info["passed"]:
                    print(json.dumps(ref_info, indent=2))
                    _print_diagnostics(ref_info)
                    return 1
                if args.match_reference_rollback:
                    exp_rb = int(ref_info["rollback_index"])

            info = inspect_avb_boot(args.image, expected_rollback_index=exp_rb)
            if ref_info and info["props"] != ref_info["props"]:
                info["issues"].append(_issue(
                    "props_mismatch",
                    "boot props differ from reference stock boot.img",
                    "Re-sign using the exact stock boot_a.img from this tablet as --reference.",
                ))
                info["passed"] = False

            print(json.dumps(info, indent=2))
            if not info["passed"]:
                _print_diagnostics(info)
                return 1
            return 0

        info = sign_boot(
            args.input,
            args.output,
            args.key,
            args.reference,
            match_reference_rollback=args.match_reference_rollback,
        )
        print(json.dumps(info, indent=2))
        return 0
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
