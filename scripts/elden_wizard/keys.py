# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Locate and verify the public AOSP test key."""
from __future__ import annotations

import base64
import hashlib
import importlib.util
from pathlib import Path
import urllib.request

from .console import c_cyan, c_green
from .network import _build_url_opener, rewrite_github_url
from .state import REPO_ROOT, SCRIPTS_DIR, WizardState

AOSP_TESTKEY_PUB_SHA1 = "2597c218aae470a130f61162feaae70afd97f011"
BUNDLED_AOSP_TESTKEY = REPO_ROOT / "keys/aosp_testkey_rsa4096.pem"
AOSP_TESTKEY_GITHUB_URL = (
    "https://raw.githubusercontent.com/aosp-mirror/platform_external_avb/"
    "main/test/data/testkey_rsa4096.pem"
)
AOSP_TESTKEY_GOOGLESOURCE_URL = (
    "https://android.googlesource.com/platform/external/avb/+/refs/heads/main/"
    "test/data/testkey_rsa4096.pem?format=TEXT"
)


def verify_aosp_testkey_pem(pem_bytes: bytes) -> bool:
    """Cryptographically verify a PEM private key's AVB RSA-4096 pubkey SHA-1 matches AOSP testkey."""
    if b"BEGIN RSA PRIVATE KEY" not in pem_bytes and b"BEGIN PRIVATE KEY" not in pem_bytes:
        return False
    try:
        from cryptography.hazmat.primitives import serialization
    except ImportError as exc:
        raise RuntimeError(
            "缺少 cryptography 依赖，无法对 AOSP testkey 执行公钥 SHA-1 密码学校验。"
        ) from exc

    spec = importlib.util.spec_from_file_location("elden_sign_boot_chk", SCRIPTS_DIR / "elden-sign-boot.py")
    if not (spec and spec.loader):
        raise RuntimeError(f"无法加载 AVB 签名模块：{SCRIPTS_DIR / 'elden-sign-boot.py'}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    try:
        key = serialization.load_pem_private_key(pem_bytes, password=None)
        pub_avb = mod.encode_avb_pubkey(key.public_key())
    except (ValueError, TypeError):
        return False
    return hashlib.sha1(pub_avb).hexdigest().lower() == AOSP_TESTKEY_PUB_SHA1


def ensure_aosp_testkey(state: WizardState, *, dry_run: bool = False) -> Path:
    """Locate bundled or local public AOSP testkey_rsa4096.pem and cryptographically verify SHA-1."""
    candidates: list[Path] = []
    if BUNDLED_AOSP_TESTKEY.is_file():
        candidates.append(BUNDLED_AOSP_TESTKEY)
    if state.avb_key_path:
        candidates.append(Path(state.avb_key_path))
    candidates.extend([
        Path(state.work_dir) / "keys/testkey_rsa4096.pem",
        REPO_ROOT.parent / "elden-9008/testkey_rsa4096.pem",
    ])
    for cand in candidates:
        if cand.is_file():
            try:
                if verify_aosp_testkey_pem(cand.read_bytes()):
                    state.avb_key_path = str(cand.resolve())
                    state.save()
                    return cand.resolve()
            except OSError:
                continue

    dst = Path(state.work_dir) / "keys/testkey_rsa4096.pem"
    gh_url = rewrite_github_url(AOSP_TESTKEY_GITHUB_URL, state.mirror_mode, state.custom_mirror_prefix)
    if dry_run:
        print(c_cyan(f"  [DRY-RUN] 将获取并验签公开 AOSP testkey_rsa4096.pem ({gh_url}) -> {dst}"))
        return dst
    if state.mirror_mode == "offline":
        raise RuntimeError("当前处于纯离线模式且未找到本地 testkey_rsa4096.pem，请放置于工作目录 keys/ 下或切换在线源。")

    dst.parent.mkdir(parents=True, exist_ok=True)
    print("  正在下载标准公开 AOSP testkey_rsa4096.pem（并核验公钥 SHA-1 2597c218...）...")
    opener = _build_url_opener(state)
    pem_bytes: bytes | None = None
    last_err: Exception | None = None
    for url, is_b64 in ((gh_url, False), (AOSP_TESTKEY_GOOGLESOURCE_URL, True)):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "elden-wizard/1.0"})
            with opener.open(req, timeout=20) as resp:
                raw = resp.read()
            cand_pem = base64.b64decode(raw) if is_b64 else raw
            if verify_aosp_testkey_pem(cand_pem):
                pem_bytes = cand_pem
                break
        except Exception as exc:
            last_err = exc
    if pem_bytes is None:
        raise RuntimeError(f"无法获取通过公钥 SHA-1 校验的 AOSP testkey（{last_err}），请在主菜单 [6] 切换镜像源后重试。")
    dst.write_bytes(pem_bytes)
    dst.chmod(0o600)
    state.avb_key_path = str(dst.resolve())
    state.save()
    print(c_green(f"  PASS 已获取并验签公开 AOSP testkey（SHA-1={AOSP_TESTKEY_PUB_SHA1[:12]}...）：{dst}"))
    return dst.resolve()
