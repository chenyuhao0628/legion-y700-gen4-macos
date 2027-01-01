# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Resolve release assets and maintain the local prebuilt and installer caches."""
from __future__ import annotations

import json
from pathlib import Path
import re
import sys
import tempfile
from typing import Any, Callable
import urllib.error
import urllib.request

from .console import c_cyan, c_green, c_yellow, run_cmd
from .network import (
    DEFAULT_RELEASE_TAG, GITHUB_API_LATEST, GITHUB_REPO, OFFICIAL_INDEX, _build_url_opener,
    _download_github_with_fallback, _release_download_url, _sha256_file,
    mirror_status_label, rewrite_github_url,
)
from .state import SCRIPTS_DIR, WizardState

PREBUILT_REQUIRED_FILES = (
    "PREBUILT-SHA256SUMS",
    "prebuilt-manifest.json",
    "elden-prebuilt-boot.tar.zst",
    "elden-prebuilt-kernel.tar.zst",
    "elden-prebuilt-userland.tar.zst",
)
LINUX_PREBUILT_REQUIRED_FILES = (
    "LINUX-PREBUILT-SHA256SUMS",
    "linux-prebuilt-manifest.json",
    "elden-linux-rootfs-fwfree.tar.zst",
)
INSTALLER_IMG_NAME = "elden-installer-gki-v4.img"
INSTALLER_SHA_NAME = "elden-installer-gki-v4.sha256"


def parse_prebuilt_sums(body: str) -> dict[str, str]:
    expected: dict[str, str] = {}
    for line in body.splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(r"([0-9a-f]{64})  (\S+)", line)
        if not match or match[2] in expected:
            raise ValueError("PREBUILT-SHA256SUMS 格式错误或文件名重复")
        expected[match[2]] = match[1]
    if set(expected) != set(PREBUILT_REQUIRED_FILES[1:]):
        raise ValueError("PREBUILT-SHA256SUMS 文件清单不完整或与发布包不匹配")
    return expected


def _parse_prebuilt_sha256sums(sums_path: Path) -> dict[str, str]:
    return parse_prebuilt_sums(sums_path.read_text(encoding="utf-8"))


def prebuilt_release_tag(manifest: dict, requested: str | None = None) -> str | None:
    """Bind the current verified payload, never a previous cache or a moving alias."""
    tag = manifest.get("release_tag")
    if tag in (None, "", "latest"):
        tag = requested
    if tag in (None, "", "latest"):
        return None
    if not isinstance(tag, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9._-]*", tag):
        raise ValueError("系统清单版本格式异常。")
    if requested not in (None, "latest", tag):
        raise ValueError("系统清单与指定版本不符。")
    return tag


def select_prebuilt_release_assets(release_json: dict[str, Any]) -> dict[str, str]:
    """Pick the 5 required Plan A prebuilt archive URLs from a GitHub Release API payload."""
    assets = {a["name"]: a["browser_download_url"] for a in release_json.get("assets", []) if "name" in a and "browser_download_url" in a}
    missing = [name for name in PREBUILT_REQUIRED_FILES if name not in assets]
    if missing:
        raise RuntimeError(f"Release {release_json.get('tag_name')} 缺少预编译包文件：{missing}")
    return {name: assets[name] for name in PREBUILT_REQUIRED_FILES}


def _verify_install_cache(state: WizardState, directory: Path, requested: str | None,
                          expected_sums_sha256: str | None, *, dry_run: bool = False) -> None:
    """Validate online and local packages identically before updating the saved cache."""
    if not dry_run and expected_sums_sha256 and _sha256_file(directory / "PREBUILT-SHA256SUMS") != expected_sums_sha256:
        raise RuntimeError("发布包在检查后发生变化，请重新检查系统更新。")
    run_cmd(
        [sys.executable, str(SCRIPTS_DIR / "builder/elden-pack-prebuilt.py"),
         "verify", "--for-install", "--dist", str(directory)],
        dry_run=dry_run,
    )
    if dry_run:
        return
    manifest = json.loads((directory / "prebuilt-manifest.json").read_bytes())
    state.prebuilt_tag = prebuilt_release_tag(manifest, requested) or ""
    state.prebuilt_dir = str(directory)
    state.save()


def ensure_prebuilt_archives(state: WizardState, *, tag: str | None = None, local_dir: Path | None = None,
                             expected_sums_sha256: str | None = None, dry_run: bool = False,
                             download: Callable[..., Path] = _download_github_with_fallback) -> Path:
    """Download (or verify local) Plan A prebuilt archives via active mirror/proxy and run compliance audit."""
    if local_dir is None and state.mirror_mode == "offline" and state.prebuilt_dir:
        local_dir = Path(state.prebuilt_dir)
    if local_dir is not None:
        target_dir = local_dir.resolve()
        missing = [n for n in PREBUILT_REQUIRED_FILES if not (target_dir / n).is_file()]
        if missing:
            raise FileNotFoundError(f"本地预编译包 {target_dir} 缺少：{', '.join(missing)}")
        print(c_green(f"  使用本地预编译包目录：{target_dir}"))
        _verify_install_cache(state, target_dir, tag, expected_sums_sha256, dry_run=dry_run)
        return target_dir
    if state.mirror_mode == "offline":
        raise RuntimeError("当前处于纯离线模式，请先在 [6] 网络与镜像源设置中指定本地预编译包目录或切换在线源。")

    rel_tag = tag or "latest"
    print(f"  正在准备预编译包（版本 {rel_tag}，源：{mirror_status_label(state)}）...")
    if dry_run:
        mock_dir = Path(state.work_dir) / "prebuilt" / rel_tag
        sample_url = OFFICIAL_INDEX if state.mirror_mode == "official" else rewrite_github_url(
            _release_download_url(rel_tag, "PREBUILT-SHA256SUMS"), state.mirror_mode, state.custom_mirror_prefix)
        print(c_cyan(f"  [DRY-RUN] 将拉取并校验 {sample_url} -> {mock_dir}"))
        return mock_dir

    # When direct or proxy without explicit tag, try GitHub API latest first (network errors fall back to /releases/latest/download/)
    raw_urls: dict[str, str] | None = None
    if tag is None and state.mirror_mode in ("direct", "proxy"):
        rel: dict[str, Any] | None = None
        try:
            opener = _build_url_opener(state)
            req = urllib.request.Request(
                GITHUB_API_LATEST,
                headers={"User-Agent": "elden-wizard/1.0", "Accept": "application/vnd.github+json"},
            )
            with opener.open(req, timeout=12) as resp:
                rel = json.loads(resp.read().decode("utf-8"))
        except (urllib.error.URLError, OSError, TimeoutError, json.JSONDecodeError) as exc:
            print(f"[WARN] 查询 GitHub Latest Release API 失败（{exc}），将回退到 /releases/latest/download/。", file=sys.stderr)
            rel_tag = "latest"
        if rel is not None:
            rel_tag = rel.get("tag_name") or "latest"
            raw_urls = select_prebuilt_release_assets(rel)

    if raw_urls is None:
        raw_urls = {name: _release_download_url(rel_tag, name) for name in PREBUILT_REQUIRED_FILES}

    dest_dir = Path(state.work_dir) / "prebuilt" / rel_tag
    dest_dir.mkdir(parents=True, exist_ok=True)

    # Download PREBUILT-SHA256SUMS first (with automatic mirror failover) to skip verified cached archives
    sums_path = download(
        raw_urls["PREBUILT-SHA256SUMS"],
        dest_dir / "PREBUILT-SHA256SUMS",
        state=state,
        expected_sha256=expected_sums_sha256,
        validator=lambda p: bool(_parse_prebuilt_sha256sums(p)),
    )
    expected = _parse_prebuilt_sha256sums(sums_path)

    for name in PREBUILT_REQUIRED_FILES:
        if name == "PREBUILT-SHA256SUMS":
            continue
        fpath = dest_dir / name
        if fpath.is_file() and _sha256_file(fpath) == expected[name]:
            print(c_green(f"  [缓存命中] {name} SHA-256 校验通过"))
            continue
        download(
            raw_urls[name],
            fpath,
            state=state,
            expected_sha256=expected[name],
        )

    _verify_install_cache(state, dest_dir, rel_tag, expected_sums_sha256)
    print(c_green(f"  PASS 预编译包 {rel_tag} 已校验就绪（零苹果/零专有固件合规）"))
    return dest_dir


def _verify_prebuilt_boot_archive_contents(
    archive_path: Path,
    *,
    require_bootconfig_stage0: bool = False,
    source_label: str = "",
) -> Path:
    from multiboot.boot_hook_elden import (  # noqa: E402
        load_prebuilt_boot_archive,
        stage0_supports_bootconfig,
    )

    parts = load_prebuilt_boot_archive(archive_path)
    missing = [name for name in ("stage0.bin", "boot-inputs/esp-shim.bin", "erhai-esp.fd") if name not in parts]
    if missing:
        raise ValueError(f"预编译引导包 {archive_path.name} 缺少必需组件：{', '.join(missing)}")
    if require_bootconfig_stage0 and not stage0_supports_bootconfig(parts["stage0.bin"]):
        src_note = f"（{source_label}）" if source_label else ""
        raise RuntimeError(
            f"当前获取的预编译引导包{src_note}中的双系统引导仍是旧版，尚未包含安卓 Recovery 放行修复，已安全中止（未修改平板）。"
            "请等待新正式版发布后再重试，或在命令行显式指定 --release-tag <版本号> / --prebuilt-boot <本地引导包路径>。"
        )
    return archive_path


def ensure_prebuilt_boot_archive(
    state: WizardState,
    *,
    tag: str | None = None,
    local_dir: Path | None = None,
    boot_archive: Path | None = None,
    require_bootconfig_stage0: bool = False,
    dry_run: bool = False,
    download: Callable[..., Path] = _download_github_with_fallback,
) -> Path:
    """Fetch and verify ONLY elden-prebuilt-boot.tar.zst (~360 KiB) without 88 MiB kernel/userland.

    Strictly follows the official `latest` release when `tag` is omitted (never silently switches
    to a Pre-release tag). When `require_bootconfig_stage0=True`, fails closed if `stage0.bin`
    lacks Pitfall #156 bootconfig support.
    """
    boot_name = "elden-prebuilt-boot.tar.zst"
    if boot_archive is not None:
        arc = boot_archive.expanduser().resolve()
        if not arc.is_file():
            raise FileNotFoundError(f"找不到指定的预编译引导包：{arc}")
        return _verify_prebuilt_boot_archive_contents(
            arc, require_bootconfig_stage0=require_bootconfig_stage0, source_label=arc.name
        )

    if local_dir is None and state.mirror_mode == "offline" and state.prebuilt_dir:
        local_dir = Path(state.prebuilt_dir)
    if local_dir is not None:
        target_dir = local_dir.expanduser().resolve()
        arc = target_dir / boot_name
        if not arc.is_file():
            raise FileNotFoundError(f"本地预编译目录 {target_dir} 缺少 {boot_name}")
        sums_path = target_dir / "PREBUILT-SHA256SUMS"
        if sums_path.is_file():
            expected = _parse_prebuilt_sha256sums(sums_path)
            if _sha256_file(arc) != expected[boot_name]:
                raise ValueError(f"本地 {boot_name} SHA-256 与 PREBUILT-SHA256SUMS 不一致")
        return _verify_prebuilt_boot_archive_contents(
            arc, require_bootconfig_stage0=require_bootconfig_stage0, source_label=str(target_dir.name)
        )

    if state.mirror_mode == "offline":
        raise RuntimeError(
            "当前处于纯离线模式且未提供本地预编译引导包，请在网络设置中指定本地目录、切换在线源，或通过 --prebuilt-boot 指定 elden-prebuilt-boot.tar.zst。"
        )

    rel_tag = tag or "latest"
    if dry_run:
        mock_path = Path(state.work_dir) / "prebuilt" / rel_tag / boot_name
        sample_url = OFFICIAL_INDEX if state.mirror_mode == "official" else rewrite_github_url(
            _release_download_url(rel_tag, boot_name), state.mirror_mode, state.custom_mirror_prefix
        )
        print(c_cyan(f"  [DRY-RUN] 将拉取并校验 {sample_url} -> {mock_path}"))
        return mock_path

    raw_urls: dict[str, str] | None = None
    if tag is None and state.mirror_mode in ("direct", "proxy"):
        rel: dict[str, Any] | None = None
        try:
            opener = _build_url_opener(state)
            req = urllib.request.Request(
                GITHUB_API_LATEST,
                headers={"User-Agent": "elden-wizard/1.0", "Accept": "application/vnd.github+json"},
            )
            with opener.open(req, timeout=12) as resp:
                rel = json.loads(resp.read().decode("utf-8"))
        except (urllib.error.URLError, OSError, TimeoutError, json.JSONDecodeError) as exc:
            print(f"[WARN] 查询 GitHub Latest Release API 失败（{exc}），将回退到 /releases/latest/download/。", file=sys.stderr)
            rel_tag = "latest"
        if rel is not None:
            rel_tag = rel.get("tag_name") or "latest"
            raw_urls = select_prebuilt_release_assets(rel)

    if raw_urls is None:
        raw_urls = {name: _release_download_url(rel_tag, name) for name in ("PREBUILT-SHA256SUMS", boot_name)}

    dest_dir = Path(state.work_dir) / "prebuilt" / rel_tag
    dest_dir.mkdir(parents=True, exist_ok=True)
    sums_path = download(
        raw_urls["PREBUILT-SHA256SUMS"],
        dest_dir / "PREBUILT-SHA256SUMS",
        state=state,
        validator=lambda p: bool(_parse_prebuilt_sha256sums(p)),
    )
    expected = _parse_prebuilt_sha256sums(sums_path)
    arc_path = dest_dir / boot_name
    if not (arc_path.is_file() and _sha256_file(arc_path) == expected[boot_name]):
        download(
            raw_urls[boot_name],
            arc_path,
            state=state,
            expected_sha256=expected[boot_name],
        )
    return _verify_prebuilt_boot_archive_contents(
        arc_path,
        require_bootconfig_stage0=require_bootconfig_stage0,
        source_label=f"版本 {rel_tag}",
    )


def ensure_linux_prebuilt_archive(state: WizardState, *, dry_run: bool = False) -> Path:
    """Download & SHA-256 verify zero-proprietary-firmware elden-linux-rootfs-fwfree.tar.zst."""
    tag = state.prebuilt_tag or "latest"
    dest_dir = Path(state.linux_prebuilt_dir) if state.linux_prebuilt_dir else (Path(state.work_dir) / "linux-prebuilt" / (tag if tag != "latest" else DEFAULT_RELEASE_TAG))
    arc_dst = dest_dir / "elden-linux-rootfs-fwfree.tar.zst"
    if dry_run:
        print(c_cyan(f"  [DRY-RUN] 将通过 {mirror_status_label(state)} 获取并核验零固件 Linux 预构建包 -> {arc_dst}"))
        return arc_dst

    if state.mirror_mode == "offline":
        if not arc_dst.is_file():
            raise RuntimeError(f"当前处于纯离线模式，请将零固件 Linux 预构建包放入：{dest_dir}")
        return arc_dst

    dest_dir.mkdir(parents=True, exist_ok=True)
    from multiboot.linux_packager import download_and_verify_linux_prebuilt  # noqa: E402

    base_url = (
        f"https://github.com/{GITHUB_REPO}/releases/latest/download"
        if tag == "latest"
        else f"https://github.com/{GITHUB_REPO}/releases/download/{tag}"
    )
    print(f"  正在通过 {mirror_status_label(state)} 下载零专有固件 Linux 预构建包（约 1.2 GB，支持断点复用）...")
    last_mb = [-1]

    def _prog(done: int, total: int) -> None:
        mb = done // (20 * 1024 * 1024)
        if mb != last_mb[0]:
            last_mb[0] = mb
            if total > 0:
                print(f"\r    Linux 预构建包 {done / (1<<20):.0f} / {total / (1<<20):.0f} MiB ({done * 100 // total}%)", end="", flush=True)
            else:
                print(f"\r    Linux 预构建包 {done / (1<<20):.0f} MiB", end="", flush=True)

    got = download_and_verify_linux_prebuilt(
        base_url,
        dest_dir,
        wizard_state=state,
        progress_cb=_prog,
    )
    print()
    state.linux_prebuilt_dir = str(dest_dir)
    state.save()
    print(c_green(f"  PASS 零专有固件 Linux 预构建包已通过 SHA-256 校验：{got['elden-linux-rootfs-fwfree.tar.zst']}"))
    return got["elden-linux-rootfs-fwfree.tar.zst"]


def ensure_on_device_installer_image(state: WizardState, *, dry_run: bool = False) -> Path:
    """Download & SHA-256 verify TB322FC zero-FW GKI v4 on-device touch installer image.

    When online, always checks the latest remote `elden-installer-gki-v4.sha256` against any
    cached image under `work_dir/installer-img/` so hotfix Release refreshes replace stale local
    caches automatically; custom external paths or offline mode continue to work as expected.
    """
    # A previous PC assembly may be pinned to an older release. The touch
    # installer has its own update stream, including replacements under one tag.
    tag = "latest"
    cache_root = (Path(state.work_dir) / "installer-img").resolve()
    dest_dir = cache_root / DEFAULT_RELEASE_TAG
    img_dst = dest_dir / INSTALLER_IMG_NAME
    sha_dst = dest_dir / INSTALLER_SHA_NAME

    saved_path = Path(state.installer_img_path).resolve() if state.installer_img_path else None
    # A self-contained test bundle must use the matching UI and engine from that build.
    bundled = SCRIPTS_DIR.parent / "bundled-installer"
    if bundled.is_dir():
        image = bundled / INSTALLER_IMG_NAME
        sums = (bundled / INSTALLER_SHA_NAME).read_text(encoding="utf-8").split()
        if sums != [_sha256_file(image), image.name]:
            raise ValueError("随包触控安装器 SHA-256 校验失败，请重新解压测试包。")
        return image
    if dry_run:
        print(c_cyan(f"  [DRY-RUN] 将通过 {mirror_status_label(state)} 获取并校验机内触控安装器 {INSTALLER_IMG_NAME} -> {img_dst}"))
        return img_dst
    if state.mirror_mode == "offline":
        if saved_path and saved_path.is_file():
            return saved_path
        if img_dst.is_file():
            return img_dst.resolve()
        raise RuntimeError(f"当前处于纯离线模式，请将 {INSTALLER_IMG_NAME} 放入：{dest_dir}")
    # Preserve an explicitly user-supplied external image outside the wizard download cache
    if saved_path and saved_path.is_file() and not saved_path.is_relative_to(cache_root):
        return saved_path

    dest_dir.mkdir(parents=True, exist_ok=True)
    raw_sha_url = _release_download_url(tag, INSTALLER_SHA_NAME)
    raw_img_url = _release_download_url(tag, INSTALLER_IMG_NAME)
    with tempfile.TemporaryDirectory(dir=dest_dir, prefix=".installer-") as tmp:
        staged_sha = _download_github_with_fallback(
            raw_sha_url,
            Path(tmp) / INSTALLER_SHA_NAME,
            state=state,
            validator=lambda p: bool(re.match(r"^[0-9a-fA-F]{64}(\s|$)", p.read_text(encoding="utf-8").strip())),
        )
        want_sha = staged_sha.read_text(encoding="utf-8").split()[0].lower()
        if img_dst.is_file() and _sha256_file(img_dst) == want_sha:
            print(c_green(f"  PASS 机内触控安装器本地缓存已是最新（{want_sha[:12]}...）：{img_dst}"))
        else:
            if img_dst.is_file():
                print(c_yellow("  检测到远端安装器镜像已更新，正在重新下载最新镜像..."))
            _download_github_with_fallback(raw_img_url, img_dst, state=state, expected_sha256=want_sha)
            print(c_green(f"  PASS 机内触控安装器校验通过（{want_sha[:12]}...）：{img_dst}"))
        staged_sha.replace(sha_dst)
    state.installer_img_path = str(img_dst.resolve())
    state.save()
    return img_dst.resolve()
