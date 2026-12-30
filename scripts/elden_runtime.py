#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Self-contained arm64 Python 3.14 runtime manager for Lenovo Y700 Gen 4 (TB322FC / elden).

Runs cleanly under Apple's stock macOS /usr/bin/python3 (3.9.6) with ZERO third-party
dependencies, ZERO Homebrew, and ZERO Xcode Command Line Tools.

Why Python 3.14 (python-build-standalone, PSF open-source):
  - Bundles stdlib `tomllib` (3.11+) AND stdlib `compression.zstd` (PEP 784, 3.14+),
    eliminating BOTH `brew install python` AND `brew install zstd` on the tablet.
  - Relocatable `.tar.gz` (~23 MiB) unpacks using stock Python 3.9 stdlib `tarfile`.
  - Installed into `/opt/elden/python/` (baked directly into APFS `Data` on fresh installs,
    or installed system-wide via `sudo python3 scripts/elden_runtime.py ensure --system`)
    or rootlessly into `~/Library/Application Support/Elden/runtime/python/` on existing tablets.

Usage:
  python3 scripts/elden_runtime.py status [--json]
  python3 scripts/elden_runtime.py ensure [--system | --dest <dir>] [--mirror <mode>] [--archive <file.tar.gz>]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path, PurePosixPath
from typing import Callable, Dict, List, Optional, Sequence, Tuple

# Pinned official Astral / PSF python-build-standalone release (verified live against GitHub Release SHA256SUMS)
PBS_RELEASE_TAG = "20261215"
PBS_SPECS: Dict[str, Dict[str, object]] = {
    "arm64": {
        "filename": "cpython-3.14.11+20261215-aarch64-apple-darwin-install_only_stripped.tar.gz",
        "url": (
            "https://github.com/astral-sh/python-build-standalone/releases/download/"
            "20261215/cpython-3.14.11%2B20261215-aarch64-apple-darwin-install_only_stripped.tar.gz"
        ),
        "bytes": 24151264,
        "sha256": "31560ea435133f1f81691492e56a84471e618ce242a835eb87e24c79c57c993c",
        "version": "3.14.11",
    },
}

SYSTEM_RUNTIME_ROOT = Path("/opt/elden/python")
USER_RUNTIME_ROOT = Path.home() / "Library/Application Support/Elden/runtime/python"
RUNTIME_CACHE_DIR = Path.home() / "Library/Caches/EldenSelfUpdate/runtime"

# Mirrors verified live against GitHub Releases (mirrors elden.py MIRROR_PRESETS)
MIRROR_PREFIXES: Dict[str, str] = {
    "direct": "",
    "ghproxy_org": "https://gh-proxy.org/",
    "wget_la": "https://wget.la/",
    "hk_ghproxy": "https://hk.gh-proxy.org/",
}
DEFAULT_FALLBACK_ORDER: Tuple[str, ...] = ("ghproxy_org", "wget_la", "direct", "hk_ghproxy")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def normalize_mirror_prefix(prefix: str) -> str:
    p = prefix.strip()
    if not p:
        return ""
    if not p.startswith(("http://", "https://")):
        p = "https://" + p
    return p.rstrip("/") + "/"


def rewrite_url(url: str, mirror_mode: str, custom_prefix: str = "") -> str:
    if mirror_mode in ("direct", "proxy", "offline"):
        return url
    if mirror_mode == "custom":
        pref = normalize_mirror_prefix(custom_prefix)
    else:
        pref = MIRROR_PREFIXES.get(mirror_mode, "")
    if pref and url.startswith(("https://github.com/", "https://raw.githubusercontent.com/")):
        return pref + url
    return url


def current_arch_spec(arch: Optional[str] = None) -> Dict[str, object]:
    m = (arch or platform.machine()).lower()
    if m in ("arm64", "aarch64"):
        return PBS_SPECS["arm64"]
    raise RuntimeError(
        "内置独立 Python 运行时目前仅固定了 macOS arm64 (Apple Silicon / Y700 四代)；"
        "检测到架构: %s" % m
    )


def python_supports_requirements(python_bin: Path, *, require_zstd: bool = False) -> Tuple[bool, str]:
    """Check whether `python_bin` is executable Python >= 3.11 (and has stdlib/module zstd if required)."""
    if not python_bin.is_file() or not os.access(str(python_bin), os.X_OK):
        return False, "not executable"
    check_expr = (
        "import sys, tomllib; "
        + ("import compression.zstd; " if require_zstd else "")
        + "print('.'.join(map(str, sys.version_info[:3])))"
    )
    try:
        res = subprocess.run(
            [str(python_bin), "-c", check_expr],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
        )
    except Exception as exc:
        return False, str(exc)
    if res.returncode != 0:
        return False, (res.stderr.strip() or ("exit %d" % res.returncode))
    return True, res.stdout.strip()


def find_existing_python(*, require_zstd: bool = False, extra_roots: Sequence[Path] = ()) -> Optional[Path]:
    """Locate an already-installed usable Python (preferring built-in /opt/elden/python & user runtime)."""
    candidates: List[Path] = []
    for root in extra_roots:
        candidates.append(Path(root) / "bin/python3")
    candidates.extend([
        SYSTEM_RUNTIME_ROOT / "bin/python3",
        USER_RUNTIME_ROOT / "bin/python3",
    ])
    # If zstd CLI is already on PATH, any Homebrew Python >= 3.11 also works;
    # if zstd CLI is missing, require Python 3.14+ with compression.zstd.
    for cand in (
        Path("/opt/homebrew/bin/python3.14"),
        Path("/opt/homebrew/bin/python3.13"),
        Path("/opt/homebrew/bin/python3.12"),
        Path("/opt/homebrew/bin/python3.11"),
        Path("/opt/homebrew/bin/python3"),
        Path("/usr/local/bin/python3"),
    ):
        candidates.append(cand)

    seen = set()
    for cand in candidates:
        try:
            key = os.path.realpath(str(cand))
        except OSError:
            key = str(cand)
        if key in seen:
            continue
        seen.add(key)
        ok, _ = python_supports_requirements(cand, require_zstd=require_zstd)
        if ok:
            return cand
    return None


def _safe_extract_runtime_tarball(archive_path: Path, dest_dir: Path) -> Path:
    """Safely unpack python-build-standalone `python/...` tar.gz into `dest_dir` atomically."""
    dest_dir = dest_dir.resolve()
    dest_dir.parent.mkdir(parents=True, exist_ok=True)
    tmp_root = Path(tempfile.mkdtemp(prefix=".elden-py-extract-", dir=str(dest_dir.parent)))
    try:
        with tarfile.open(str(archive_path), "r:gz") as tf:
            members = tf.getmembers()
            for m in members:
                rel = PurePosixPath(m.name)
                if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                    raise ValueError("Unsafe runtime archive member path: %r" % m.name)
                if m.isdev() or m.isfifo():
                    raise ValueError("Unsupported runtime archive entry type: %r" % m.name)
                if m.issym() or m.islnk():
                    link = PurePosixPath(m.linkname)
                    if link.is_absolute() or ".." in link.parts:
                        # Allow standard relative internal links inside python/ tree
                        resolved = (tmp_root / rel.parent / link).resolve()
                        if not str(resolved).startswith(str(tmp_root.resolve()) + os.sep):
                            raise ValueError("Unsafe symlink in runtime archive: %r -> %r" % (m.name, m.linkname))
            # Python 3.12+ supports filter="data" / "tar"; keep Python 3.9 compatible here.
            tf.extractall(path=str(tmp_root))

        extracted_root = tmp_root / "python"
        if not (extracted_root / "bin/python3").is_file():
            raise RuntimeError("解压后的内置 Python 目录缺少 python/bin/python3")

        backup_dir = None
        if dest_dir.exists():
            backup_dir = dest_dir.with_name(dest_dir.name + ".old")
            if backup_dir.exists():
                shutil.rmtree(str(backup_dir))
            dest_dir.rename(backup_dir)
        try:
            extracted_root.rename(dest_dir)
        except Exception:
            if backup_dir is not None and backup_dir.exists() and not dest_dir.exists():
                backup_dir.rename(dest_dir)
            raise
        if backup_dir is not None and backup_dir.exists():
            shutil.rmtree(str(backup_dir), ignore_errors=True)
    finally:
        if tmp_root.exists():
            shutil.rmtree(str(tmp_root), ignore_errors=True)

    py_bin = dest_dir / "bin/python3"
    ok, info = python_supports_requirements(py_bin, require_zstd=True)
    if not ok:
        raise RuntimeError("内置 Python 3.14 安装自检失败: %s" % info)
    return py_bin


def _download_archive(
    url: str,
    dst: Path,
    *,
    proxy_url: str = "",
    timeout_s: int = 90,
) -> Path:
    dst.parent.mkdir(parents=True, exist_ok=True)
    part = dst.with_name(dst.name + ".part")
    if proxy_url.strip():
        opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": proxy_url.strip(), "https": proxy_url.strip()})
        )
    else:
        opener = urllib.request.build_opener()
    req = urllib.request.Request(url, headers={"User-Agent": "elden-runtime/1.0"})
    with opener.open(req, timeout=timeout_s) as resp, part.open("wb") as out:
        total = int(resp.headers.get("Content-Length") or 0)
        done = 0
        while True:
            chunk = resp.read(256 * 1024)
            if not chunk:
                break
            out.write(chunk)
            done += len(chunk)
            if total > 0 and sys.stderr.isatty():
                pct = min(100, int(done * 100 / total))
                sys.stderr.write(
                    "\r  [内置 Python 3.14] 下载进度: %3d%% (%.1f/%.1f MiB)"
                    % (pct, done / (1 << 20), total / (1 << 20))
                )
                sys.stderr.flush()
    if sys.stderr.isatty():
        sys.stderr.write("\n")
    os.replace(str(part), str(dst))
    return dst


def ensure_runtime_archive(
    *,
    cache_dir: Path = RUNTIME_CACHE_DIR,
    mirror_mode: str = "ghproxy_org",
    custom_mirror_prefix: str = "",
    proxy_url: str = "",
    local_archive: Optional[Path] = None,
    arch: Optional[str] = None,
    confirm_fallback: Optional[Callable[[str, str, Exception], bool]] = None,
) -> Path:
    """Return a SHA-256-verified local python-build-standalone .tar.gz (downloading via mirror if needed)."""
    spec = current_arch_spec(arch)
    want_sha = str(spec["sha256"])
    want_bytes = int(spec["bytes"])
    filename = str(spec["filename"])
    base_url = str(spec["url"])

    if local_archive is not None:
        lp = Path(local_archive).expanduser().resolve()
        if not lp.is_file():
            raise FileNotFoundError("指定的内置 Python 归档不存在: %s" % lp)
        got = sha256_file(lp)
        if got != want_sha:
            raise ValueError(
                "本地内置 Python 归档 SHA-256 不匹配: got %s, expected %s" % (got, want_sha)
            )
        return lp

    cached = Path(cache_dir).expanduser().resolve() / filename
    if cached.is_file() and cached.stat().st_size == want_bytes and sha256_file(cached) == want_sha:
        return cached

    if mirror_mode == "offline":
        raise RuntimeError(
            "当前为离线模式且本地缓存未找到内置 Python 3.14 归档 (%s)；"
            "请传入 --runtime-archive <tar.gz> 或切换在线镜像源。" % cached
        )

    # Try requested mirror first, then automatic fallbacks (unless proxy/custom explicitly forced)
    if mirror_mode in ("proxy", "custom"):
        modes_to_try: List[str] = [mirror_mode]
    else:
        modes_to_try = [mirror_mode] + [m for m in DEFAULT_FALLBACK_ORDER if m != mirror_mode]

    last_err: Optional[Exception] = None
    for index, mode in enumerate(modes_to_try):
        url = rewrite_url(base_url, mode, custom_mirror_prefix)
        sys.stderr.write("==> 首次自动安装内置 Python %s 运行时（免 Homebrew / 免 zstd，源：%s）...\n" % (spec["version"], mode))
        try:
            _download_archive(url, cached, proxy_url=(proxy_url if mode == "proxy" else ""))
            got_sha = sha256_file(cached)
            got_sz = cached.stat().st_size
            if got_sz != want_bytes or got_sha != want_sha:
                cached.unlink()
                raise ValueError(
                    "下载归档校验失败 (size=%d/%d, sha256=%s/%s)"
                    % (got_sz, want_bytes, got_sha[:12], want_sha[:12])
                )
            return cached
        except Exception as exc:
            last_err = exc
            if index + 1 == len(modes_to_try):
                break
            if confirm_fallback:
                if not confirm_fallback(mode, modes_to_try[index + 1], exc):
                    break
                continue
            sys.stderr.write("    [回退] 源 %s 拉取失败（%s），尝试下一个源...\n" % (mode, exc))
            continue

    raise RuntimeError("无法下载已验签的内置 Python 3.14 运行时（最后错误: %s）" % last_err)


def install_builtin_python(
    *,
    dest_dir: Optional[Path] = None,
    system: bool = False,
    mirror_mode: str = "ghproxy_org",
    custom_mirror_prefix: str = "",
    proxy_url: str = "",
    local_archive: Optional[Path] = None,
    cache_dir: Path = RUNTIME_CACHE_DIR,
    force: bool = False,
    confirm_fallback: Optional[Callable[[str, str, Exception], bool]] = None,
) -> Path:
    """Ensure built-in standalone Python 3.14 is unpacked & verified at `dest_dir` and return bin/python3."""
    target = Path(dest_dir).expanduser().resolve() if dest_dir else (SYSTEM_RUNTIME_ROOT if system else USER_RUNTIME_ROOT)
    py_bin = target / "bin/python3"
    if not force:
        ok, _ = python_supports_requirements(py_bin, require_zstd=True)
        if ok:
            return py_bin

    archive = ensure_runtime_archive(
        cache_dir=cache_dir,
        mirror_mode=mirror_mode,
        custom_mirror_prefix=custom_mirror_prefix,
        proxy_url=proxy_url,
        confirm_fallback=confirm_fallback,
        local_archive=local_archive,
    )
    py_bin = _safe_extract_runtime_tarball(archive, target)
    sys.stderr.write("==> PASS ✅ 内置 Python 3.14（含 tomllib + compression.zstd）已就绪：%s\n" % py_bin)
    return py_bin


def ensure_builtin_python_for_exec(
    *,
    mirror_mode: str = "ghproxy_org",
    custom_mirror_prefix: str = "",
    proxy_url: str = "",
    local_archive: Optional[Path] = None,
    require_zstd: bool = True,
    confirm_fallback: Optional[Callable[[str, str, Exception], bool]] = None,
) -> Path:
    """Return a ready Python 3.11+/3.14+ executable, auto-bootstrapping built-in Python 3.14 if absent."""
    has_zstd_cli = shutil.which("zstd") is not None
    need_stdlib_zstd = require_zstd and (not has_zstd_cli)

    existing = find_existing_python(require_zstd=need_stdlib_zstd)
    if existing is not None:
        return existing

    # Prefer system /opt/elden/python if root/writable, otherwise rootless user Application Support dir
    use_system = os.geteuid() == 0 or (
        SYSTEM_RUNTIME_ROOT.parent.is_dir() and os.access(str(SYSTEM_RUNTIME_ROOT.parent), os.W_OK)
    )
    return install_builtin_python(
        system=use_system,
        mirror_mode=mirror_mode,
        custom_mirror_prefix=custom_mirror_prefix,
        proxy_url=proxy_url,
        confirm_fallback=confirm_fallback,
        local_archive=local_archive,
    )


def inspect_runtime_status() -> Dict[str, object]:
    sys_ok, sys_ver = python_supports_requirements(SYSTEM_RUNTIME_ROOT / "bin/python3", require_zstd=True)
    usr_ok, usr_ver = python_supports_requirements(USER_RUNTIME_ROOT / "bin/python3", require_zstd=True)
    best = find_existing_python(require_zstd=(shutil.which("zstd") is None))
    macho_cands = [
        Path("/opt/elden/bin/macho-inventory"),
        Path("/usr/local/libexec/elden-macho-inventory"),
    ]
    macho_found = next((str(p) for p in macho_cands if p.is_file() and os.access(str(p), os.X_OK)), None)
    return {
        "current_python": sys.executable,
        "current_version": ".".join(map(str, sys.version_info[:3])),
        "system_builtin_python": str(SYSTEM_RUNTIME_ROOT / "bin/python3") if sys_ok else None,
        "system_builtin_version": sys_ver if sys_ok else None,
        "user_builtin_python": str(USER_RUNTIME_ROOT / "bin/python3") if usr_ok else None,
        "user_builtin_version": usr_ver if usr_ok else None,
        "best_usable_python": str(best) if best else None,
        "zstd_cli": shutil.which("zstd"),
        "prebuilt_macho_inventory": macho_found,
        "pinned_release": PBS_RELEASE_TAG,
        "pinned_arm64_sha256": PBS_SPECS["arm64"]["sha256"],
    }


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_st = sub.add_parser("status", help="Inspect built-in Python 3.14 & tool availability")
    p_st.add_argument("--json", action="store_true", help="Output JSON")

    p_en = sub.add_parser("ensure", help="Install or verify built-in Python 3.14 runtime")
    p_en.add_argument("--system", action="store_true", help="Install into /opt/elden/python (requires root/writable /opt)")
    p_en.add_argument("--dest", type=Path, default=None, help="Custom installation directory")
    p_en.add_argument("--mirror", default="ghproxy_org", help="Mirror preset (ghproxy_org, wget_la, hk_ghproxy, direct, custom, proxy, offline)")
    p_en.add_argument("--custom-mirror", default="", help="Custom GitHub mirror prefix")
    p_en.add_argument("--proxy", default="", help="HTTP/SOCKS proxy URL")
    p_en.add_argument("--archive", type=Path, default=None, help="Use a pre-downloaded local .tar.gz")
    p_en.add_argument("--cache-dir", type=Path, default=RUNTIME_CACHE_DIR, help="Download cache directory")
    p_en.add_argument("--force", action="store_true", help="Force reinstall even if already present")

    args = ap.parse_args(argv)
    try:
        if args.cmd == "status":
            st = inspect_runtime_status()
            if args.json:
                print(json.dumps(st, indent=2, ensure_ascii=False))
            else:
                for k, v in st.items():
                    print("%-26s: %s" % (k, v))
            return 0

        py_bin = install_builtin_python(
            dest_dir=args.dest,
            system=args.system,
            mirror_mode=args.mirror,
            custom_mirror_prefix=args.custom_mirror,
            proxy_url=args.proxy,
            local_archive=args.archive,
            cache_dir=args.cache_dir,
            force=args.force,
        )
        print(str(py_bin))
        return 0
    except Exception as exc:
        sys.stderr.write("FAIL: %s\n" % exc)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
