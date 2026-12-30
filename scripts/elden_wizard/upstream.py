# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Prepare the pinned source tree and apply the board patch series."""
from __future__ import annotations

import hashlib
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
import tempfile
from typing import Callable

from .console import c_cyan, c_green, run_cmd
from .network import _download_github_with_fallback, build_network_env, mirror_status_label, rewrite_github_url
from .state import REPO_ROOT, WizardState

UPSTREAM_GIT_URL = "https://github.com/yzddmr6/onepluspad-2pro-macos.git"
UPSTREAM_PINNED_COMMIT = "4c19514fc7847b5dd0d81e6828c0347e28923fb3"
UPSTREAM_TARBALL_URL = (
    f"https://github.com/yzddmr6/onepluspad-2pro-macos/archive/{UPSTREAM_PINNED_COMMIT}.tar.gz"
)
PATCH_SERIES_DIR = REPO_ROOT / "patches/v1.0.0-elden"


def _has_working_git() -> bool:
    git_bin = shutil.which("git")
    if not git_bin:
        return False
    try:
        res = subprocess.run([git_bin, "--version"], capture_output=True, timeout=5)
        return res.returncode == 0
    except Exception:
        return False


def _prepare_upstream_via_tarball(state: WizardState, target: Path, series: list[str],
                                  download: Callable[..., Path] = _download_github_with_fallback) -> None:
    """Zero-git upstream fetcher + stock `/usr/bin/patch` applier (works without Xcode CLT)."""
    patch_bin = shutil.which("patch") or "/usr/bin/patch"
    if not Path(patch_bin).is_file():
        raise RuntimeError("未找到 git 或 /usr/bin/patch，无法准备上游驱动补丁树。")
    tar_cache = Path(state.work_dir) / "upstream" / f"onepluspad-2pro-macos-{UPSTREAM_PINNED_COMMIT[:12]}.tar.gz"
    if not tar_cache.is_file() or not tarfile.is_tarfile(tar_cache):
        if state.mirror_mode == "offline":
            raise RuntimeError(f"纯离线模式需要本地上游仓库或源码压缩包 {tar_cache}")
        print(f"  [免 git 模式] 正在通过 {mirror_status_label(state)} 下载上游源码压缩包...")
        download(
            UPSTREAM_TARBALL_URL,
            tar_cache,
            state=state,
            validator=lambda p: tarfile.is_tarfile(p),
        )

    tmp_extract = Path(tempfile.mkdtemp(prefix=".upstream-extract-", dir=str(target.parent)))
    try:
        with tarfile.open(tar_cache, "r:gz") as tf:
            for m in tf.getmembers():
                rel = PurePosixPath(m.name)
                if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                    raise ValueError(f"Unsafe upstream tarball member: {m.name!r}")
                if m.isdev() or m.isfifo():
                    raise ValueError(f"Unsupported upstream tarball entry: {m.name!r}")
            tf.extractall(path=tmp_extract)
        top_dirs = [p for p in tmp_extract.iterdir() if p.is_dir()]
        if len(top_dirs) != 1:
            raise RuntimeError(f"上游源码压缩包顶层目录异常: {top_dirs}")
        unpacked = top_dirs[0]
        shutil.move(str(unpacked), str(target))
    finally:
        shutil.rmtree(tmp_extract, ignore_errors=True)

    for p in series:
        pf = (PATCH_SERIES_DIR / p).resolve()
        res = subprocess.run(
            [patch_bin, "-p1", "--batch", "--forward", "-i", str(pf)],
            cwd=str(target),
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"patch 应用 {p} 失败:\n{res.stdout[-400:]}\n{res.stderr[-400:]}")
    rejs = list(target.rglob("*.rej"))
    if rejs:
        raise RuntimeError(f"patch 应用产生未合并冲突文件: {[str(r) for r in rejs[:5]]}")


def _prepare_upstream_via_git(state: WizardState, target: Path, series: list[str], source: Path | None) -> None:
    url = rewrite_github_url(UPSTREAM_GIT_URL, state.mirror_mode, state.custom_mirror_prefix)
    env = build_network_env(state)
    run_cmd(["git", "clone", "--no-checkout", "--no-hardlinks", "--", str(source or url), str(target)], env=env)
    git = ["git", "-C", str(target)]
    if source and state.mirror_mode != "offline":
        exists = subprocess.run([*git, "cat-file", "-e", UPSTREAM_PINNED_COMMIT], capture_output=True)
        if exists.returncode:
            run_cmd([*git, "fetch", url, UPSTREAM_PINNED_COMMIT], env=env)
    run_cmd([*git, "checkout", "--detach", UPSTREAM_PINNED_COMMIT])
    for name in series:
        run_cmd([*git, "apply", str(PATCH_SERIES_DIR / name)])


def _source_stamp(board: Path, series: list[str]) -> str:
    digest = hashlib.sha256(UPSTREAM_PINNED_COMMIT.encode())
    for name in series:
        digest.update((PATCH_SERIES_DIR / name).read_bytes())
    for path in sorted(board.rglob("*")):
        if path.is_file():
            digest.update(path.relative_to(board).as_posix().encode())
            digest.update(path.read_bytes())
    return digest.hexdigest()


def ensure_patched_upstream(state: WizardState, *, dry_run: bool = False, prefer_tarball: bool = False,
                            download: Callable[..., Path] = _download_github_with_fallback) -> Path:
    """Apply the pinned series in a private tree and publish it only after all patches succeed."""
    cache = Path(state.work_dir) / "upstream"
    source = Path(state.upstream_dir) if state.upstream_dir else cache / "onepluspad-2pro-macos"
    series = [line.strip() for line in (PATCH_SERIES_DIR / "series").read_text().splitlines()
              if line.strip() and not line.lstrip().startswith("#")]
    board = REPO_ROOT / "boards/elden"
    stamp = _source_stamp(board, series)
    target = cache / f"onepluspad-2pro-macos-{stamp[:16]}"
    stamp_file = target / ".elden-wizard-stamp"

    def cache_ready() -> bool:
        return stamp_file.is_file() and stamp_file.read_text().strip() == stamp

    if cache_ready():
        print(c_green(f"  [缓存命中] 上游代码树与补丁已是最新：{target}"))
    else:
        local_git = source if (source / ".git").exists() else None
        use_git = not prefer_tarball and _has_working_git() and (local_git is not None or state.mirror_mode != "offline")
        if dry_run:
            mode = "git" if use_git else "免 git tarball+patch"
            url = UPSTREAM_GIT_URL if use_git else UPSTREAM_TARBALL_URL
            origin = local_git if use_git and local_git else rewrite_github_url(url, state.mirror_mode, state.custom_mirror_prefix)
            print(c_cyan(f"  [DRY-RUN] 将以 [{mode}] 准备上游 {origin} @ {UPSTREAM_PINNED_COMMIT[:10]} 并应用 {len(series)} 个补丁 -> {target}"))
            return target

        # A user-supplied checkout and the previous cache are read-only inputs.
        cache.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache, prefix=".prepare-") as tmp:
            staged = Path(tmp) / "source"
            if use_git:
                _prepare_upstream_via_git(state, staged, series, local_git)
            else:
                _prepare_upstream_via_tarball(state, staged, series, download)
            dst_board = staged / "boards/elden"
            if dst_board.exists():
                shutil.rmtree(dst_board)
            shutil.copytree(board, dst_board)
            (staged / stamp_file.name).write_text(stamp + "\n")
            try:
                staged.rename(target)
            except OSError:
                # Another wizard may have finished the same revision first.
                if not cache_ready():
                    raise
        print(c_green(f"  PASS 上游代码树与 {len(series)} 个 elden 补丁准备完成"))

    if not dry_run:
        state.upstream_dir = str(target)
        state.save()
    return target
