# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Mirror selection, proxy settings and verified downloads."""
from __future__ import annotations

from collections import deque
import concurrent.futures
from contextvars import ContextVar
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time
from typing import Any, Callable
import urllib.request

from .console import c_yellow
from .state import WizardState

OFFICIAL_SITE = "https://elden.0v0.live"
OFFICIAL_INDEX = OFFICIAL_SITE + "/api/v1/downloads/manifest"
GITHUB_REPO = "chenyuhao0628/legion-y700-gen4-macos"
DEFAULT_RELEASE_TAG = "v1.1.3-elden"
GITHUB_API_LATEST = f"https://api.github.com/repos/{GITHUB_REPO}/releases/latest"
_OFFICIAL_RELEASE_RE = re.compile(
    rf"^https://github\.com/{re.escape(GITHUB_REPO)}/releases/"
    r"(?:latest/download|download/(?P<tag>[^/]+))/(?P<name>[^/?#]+)$"
)
_OFFICIAL_MANIFEST_CACHE: dict[str, Any] | None = None


MIRROR_PRESETS: dict[str, dict[str, str]] = {
    "direct": {"label": "直连 GitHub 官方（海外或已开透明代理推荐）", "prefix": ""},
    "ghproxy_org": {"label": "国内加速源 1（gh-proxy.org）", "prefix": "https://gh-proxy.org/"},
    "wget_la": {"label": "国内加速源 2（wget.la）", "prefix": "https://wget.la/"},
    "hk_ghproxy": {"label": "国内加速源 3（hk.gh-proxy.org）", "prefix": "https://hk.gh-proxy.org/"},
    "custom": {"label": "自定义 GitHub 加速前缀（如自建 Cloudflare Worker）", "prefix": ""},
    "proxy": {"label": "本地 HTTP / SOCKS5 代理（如 http://127.0.0.1:7890）", "prefix": ""},
    "offline": {"label": "纯离线模式（仅使用本地已下载的预编译包与上游目录）", "prefix": ""},
}
MIRROR_FALLBACK_ORDER: tuple[str, ...] = ("ghproxy_org", "wget_la", "hk_ghproxy", "direct")
DOWNLOAD_READ_CHUNK_BYTES = 64 * 1024
FAILOVER_SOCKET_TIMEOUT_S = 15.0
LOW_SPEED_GRACE_S = 6.0
LOW_SPEED_WINDOW_S = 15.0
LOW_SPEED_MIN_BPS = 32 * 1024
LOW_SPEED_MIN_FILE_BYTES = 256 * 1024
_TRANSFER_OPTIONS: ContextVar[tuple[float, bool]] = ContextVar("_TRANSFER_OPTIONS", default=(30.0, False))


class DownloadStalledError(TimeoutError):
    """Raised when a non-final download source stays below minimum throughput for the stall window."""


class _LowSpeedGuard:
    def __init__(self, *, enabled: bool, total_bytes: int) -> None:
        self.enabled = enabled and (total_bytes == 0 or total_bytes >= LOW_SPEED_MIN_FILE_BYTES)
        self.total_bytes = total_bytes
        now = time.monotonic()
        self.start_t = now
        self.samples: deque[tuple[float, int]] = deque([(now, 0)])

    def update(self, done_bytes: int) -> None:
        if not self.enabled or (self.total_bytes > 0 and done_bytes >= self.total_bytes):
            return
        now = time.monotonic()
        self.samples.append((now, done_bytes))
        while len(self.samples) > 1 and (now - self.samples[1][0]) >= LOW_SPEED_WINDOW_S:
            self.samples.popleft()
        if (now - self.start_t) < LOW_SPEED_GRACE_S:
            return
        oldest_t, oldest_b = self.samples[0]
        span = now - oldest_t
        if span >= LOW_SPEED_WINDOW_S:
            rate = (done_bytes - oldest_b) / span
            if rate < LOW_SPEED_MIN_BPS:
                raise DownloadStalledError(
                    f"下载速率过慢 ({rate / 1024:.1f} KiB/s < {LOW_SPEED_MIN_BPS / 1024:.0f} KiB/s，持续 {span:.0f}s)"
                )


def _read_chunk(resp, size: int = DOWNLOAD_READ_CHUNK_BYTES) -> bytes:
    reader = getattr(resp, "read1", None)
    if callable(reader):
        return reader(size)
    return resp.read(size)


def normalize_mirror_prefix(prefix: str) -> str:
    p = prefix.strip()
    if not p:
        return ""
    if not p.startswith(("http://", "https://")):
        p = "https://" + p
    return p.rstrip("/") + "/"


def get_mirror_prefix(mirror_mode: str, custom_prefix: str = "") -> str:
    if mirror_mode == "custom":
        return normalize_mirror_prefix(custom_prefix)
    spec = MIRROR_PRESETS.get(mirror_mode)
    return spec["prefix"] if spec else ""


def rewrite_github_url(url: str, mirror_mode: str, custom_prefix: str = "") -> str:
    """Rewrite github.com / raw.githubusercontent.com URLs through an active prefix mirror."""
    if mirror_mode in ("direct", "proxy", "offline"):
        return url
    prefix = get_mirror_prefix(mirror_mode, custom_prefix)
    if not prefix:
        return url
    if url.startswith(("https://github.com/", "https://raw.githubusercontent.com/")):
        return prefix + url
    return url


def build_network_env(state: WizardState) -> dict[str, str]:
    """Return process env with proxy variables applied when mirror_mode == 'proxy'."""
    env = dict(os.environ)
    if state.mirror_mode == "proxy" and state.proxy_url.strip():
        px = state.proxy_url.strip()
        for k in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
            env[k] = px
    return env


def _build_url_opener(state: WizardState | None) -> urllib.request.OpenerDirector:
    if state is not None and state.mirror_mode == "proxy" and state.proxy_url.strip():
        px = state.proxy_url.strip()
        return urllib.request.build_opener(urllib.request.ProxyHandler({"http": px, "https": px}))
    return urllib.request.build_opener()


def _release_download_url(tag: str, filename: str) -> str:
    if not tag or tag == "latest":
        return f"https://github.com/{GITHUB_REPO}/releases/latest/download/{filename}"
    return f"https://github.com/{GITHUB_REPO}/releases/download/{tag}/{filename}"


def probe_mirrors(
    *,
    custom_prefix: str = "",
    proxy_url: str = "",
    tag: str = "latest",
    timeout_s: float = 6.0,
) -> list[dict[str, Any]]:
    """Concurrently measure latency & authenticity of GitHub direct + mirrors against PREBUILT-SHA256SUMS."""
    base_url = _release_download_url(tag, "PREBUILT-SHA256SUMS")
    candidates: list[tuple[str, str, str]] = [
        ("direct", base_url, ""),
        ("ghproxy_org", rewrite_github_url(base_url, "ghproxy_org"), ""),
        ("wget_la", rewrite_github_url(base_url, "wget_la"), ""),
        ("hk_ghproxy", rewrite_github_url(base_url, "hk_ghproxy"), ""),
    ]
    if custom_prefix.strip():
        candidates.append(("custom", rewrite_github_url(base_url, "custom", custom_prefix), ""))
    if proxy_url.strip():
        candidates.append(("proxy", base_url, proxy_url.strip()))

    def _one(mode: str, url: str, px: str) -> dict[str, Any]:
        t0 = time.monotonic()
        try:
            opener = (
                urllib.request.build_opener(urllib.request.ProxyHandler({"http": px, "https": px}))
                if px
                else urllib.request.build_opener()
            )
            req = urllib.request.Request(url, headers={"User-Agent": "elden-wizard/1.0"})
            with opener.open(req, timeout=timeout_s) as resp:
                body = resp.read(16384).decode("utf-8", errors="ignore")
            ms = int((time.monotonic() - t0) * 1000)
            valid = bool(re.search(r"[0-9a-fA-F]{64}\s+\*?elden-prebuilt-boot\.tar\.zst", body))
            if not valid:
                return {"mode": mode, "url": url, "ok": False, "latency_ms": ms, "error": "返回内容非有效 SHA256SUMS（可能被劫持或 404）"}
            return {"mode": mode, "url": url, "ok": True, "latency_ms": ms, "error": ""}
        except Exception as exc:
            ms = int((time.monotonic() - t0) * 1000)
            return {"mode": mode, "url": url, "ok": False, "latency_ms": ms, "error": str(exc)[:90]}

    results: list[dict[str, Any]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(candidates)) as ex:
        futs = [ex.submit(_one, m, u, px) for m, u, px in candidates]
        for fut in concurrent.futures.as_completed(futs):
            results.append(fut.result())
    results.sort(key=lambda r: (0 if r["ok"] else 1, r["latency_ms"]))
    return results


def mirror_status_label(state: WizardState) -> str:
    m = state.mirror_mode
    if m == "proxy" and state.proxy_url:
        return f"本地代理 ({state.proxy_url})"
    if m == "custom" and state.custom_mirror_prefix:
        return f"自定义镜像 ({state.custom_mirror_prefix})"
    if m == "official":
        return "官网镜像（elden.0v0.live）"
    if m == "offline":
        return "纯离线模式"
    return MIRROR_PRESETS.get(m, {}).get("label", m)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _parse_official_release_asset(url: str) -> tuple[str, str] | None:
    """Return (want_tag, filename) when url targets a Release asset of this repository."""
    m = _OFFICIAL_RELEASE_RE.match(url)
    if not m:
        return None
    return (m.group("tag") or "latest"), m.group("name")


def official_release(payload: dict, requested: str) -> tuple[str, dict[str, dict]]:
    """Select a pinned tag across channels, or the first stable release on legacy and new sites."""
    rows = payload.get("releases") if isinstance(payload, dict) else None
    if not isinstance(rows, list):
        raise ValueError("官网镜像清单格式异常。")
    for row in rows:
        if not isinstance(row, dict):
            continue
        tag = row.get("tag")
        if requested == "latest":
            if row.get("prerelease", False) is not False:
                continue
        elif requested != tag:
            continue
        if not isinstance(tag, str) or not re.fullmatch(r"v[0-9]+(?:\.[0-9]+)*-elden", tag):
            raise ValueError("官网镜像版本标签异常。")
        assets: dict[str, dict] = {}
        for asset in row.get("assets") or []:
            name = asset.get("name") if isinstance(asset, dict) else None
            if not isinstance(name, str) or name in assets:
                raise ValueError("官网镜像附件名缺失或重复。")
            assets[name] = asset
        return tag, assets
    raise ValueError(f"官网镜像尚未同步指定版本 {requested}。")


def official_asset(tag: str, assets: dict[str, dict], name: str, expected: str | None = None) -> tuple[str, str, int]:
    """Accept any published project asset with a canonical path, size and matching digest."""
    asset = assets.get(name, {})
    sha = asset.get("sha256")
    size = asset.get("size")
    path = f"/downloads/{tag}/{sha}/{name}"
    if (
        not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.+-]{0,200}", name)
        or not isinstance(sha, str)
        or not re.fullmatch(r"[0-9a-f]{64}", sha)
        or asset.get("path") != path
        or type(size) is not int
        or not (0 < size <= 2 << 30)
    ):
        raise ValueError(f"官网镜像缺少 {name} 或校验元数据异常。")
    if expected is not None and sha != expected.lower().strip():
        raise ValueError(f"官网镜像 {name} 摘要不匹配。")
    return OFFICIAL_SITE + path, sha, size


def _resolve_official_release_asset(
    raw_url: str,
    *,
    state: WizardState | None,
    expected_sha256: str | None = None,
) -> tuple[str, str, int]:
    """Cache the index, not the selection: one wizard session may request multiple tags."""
    global _OFFICIAL_MANIFEST_CACHE
    parsed = _parse_official_release_asset(raw_url)
    if parsed is None:
        raise ValueError("官网镜像仅支持本项目 Release 资产。")
    want_tag, filename = parsed
    if _OFFICIAL_MANIFEST_CACHE is None:
        opener = _build_url_opener(state)
        req = urllib.request.Request(OFFICIAL_INDEX, headers={"User-Agent": "elden-wizard/1.0"})
        with opener.open(req, timeout=FAILOVER_SOCKET_TIMEOUT_S) as resp:
            _OFFICIAL_MANIFEST_CACHE = json.loads(resp.read(4 << 20))
    tag, assets = official_release(_OFFICIAL_MANIFEST_CACHE, want_tag)
    return official_asset(tag, assets, filename, expected_sha256)


def candidate_mirror_modes(state: WizardState, raw_url: str = "") -> list[str]:
    """Return ordered mirror modes to try (respecting explicit proxy/custom/offline).

    When `raw_url` targets a Release asset of this repository, `official` (elden.0v0.live)
    is honored as primary if configured and appended as a final failover source otherwise.
    For third-party GitHub URLs (or omitted `raw_url`), `official` is skipped so a saved
    `mirror_mode="official"` never degenerates into unaccelerated GitHub direct.
    """
    cur = state.mirror_mode or "direct"
    if cur in ("proxy", "custom", "offline"):
        return [cur]
    official_eligible = bool(raw_url and _parse_official_release_asset(raw_url) is not None)
    out: list[str] = []
    if cur != "official" or official_eligible:
        out.append(cur)
    for m in MIRROR_FALLBACK_ORDER:
        if m not in out:
            out.append(m)
    if official_eligible and "official" not in out:
        out.append("official")
    return out


def _download_with_progress(url: str, dst: Path, *, state: WizardState | None = None,
                            progress_cb: Callable[[int, int], None] | None = None) -> Path:
    timeout_s, low_speed_abort = _TRANSFER_OPTIONS.get()
    opener = _build_url_opener(state)
    req = urllib.request.Request(url, headers={"User-Agent": "elden-wizard/1.0"})
    with opener.open(req, timeout=timeout_s) as resp, dst.open("wb") as out:
        total = int(resp.headers.get("Content-Length") or 0)
        done = 0
        guard = _LowSpeedGuard(enabled=low_speed_abort, total_bytes=total)
        while chunk := _read_chunk(resp, DOWNLOAD_READ_CHUNK_BYTES):
            out.write(chunk)
            done += len(chunk)
            if progress_cb:
                progress_cb(done, total)
            elif total > 0 and sys.stdout.isatty():
                pct = min(100, int(done * 100 / total))
                print(f"\r  下载 {dst.name}: {pct:3d}% ({done / (1 << 20):.1f}/{total / (1 << 20):.1f} MiB)", end="", flush=True)
            guard.update(done)
        if total and done != total:
            raise IOError(f"{dst.name} 下载不完整，预期 {total} 字节，实际 {done} 字节")
    if sys.stdout.isatty():
        print()
    return dst


def _download_ranges(url: str, dst: Path, state: WizardState, size: int,
                     progress_cb: Callable[[int, int], None] | None = None) -> None:
    """Fetch a known-size mirror file sequentially through the same download slot."""
    timeout_s, low_speed_abort = _TRANSFER_OPTIONS.get()
    opener = _build_url_opener(state)
    block = 4 << 20
    guard = _LowSpeedGuard(enabled=low_speed_abort, total_bytes=size)
    done = 0
    with dst.open("wb") as out:
        for start in range(0, size, block):
            end = min(size, start + block) - 1
            want_len = end - start + 1
            req = urllib.request.Request(
                url,
                headers={"Range": f"bytes={start}-{end}", "User-Agent": "elden-wizard/1.0"},
            )
            with opener.open(req, timeout=timeout_s) as resp:
                if resp.status != 206 or resp.headers.get("Content-Range") != f"bytes {start}-{end}/{size}":
                    raise ValueError(f"{dst.name} 分段响应不匹配。")
                got = 0
                while got < want_len:
                    chunk = _read_chunk(resp, min(DOWNLOAD_READ_CHUNK_BYTES, want_len - got))
                    if not chunk:
                        break
                    out.write(chunk)
                    got += len(chunk)
                    done += len(chunk)
                    if progress_cb:
                        progress_cb(done, size)
                    guard.update(done)
                if got != want_len:
                    raise ValueError(f"{dst.name} 分段下载不完整。")
            if not progress_cb and sys.stdout.isatty():
                print(f"\r  下载 {dst.name}: {(end + 1) * 100 // size:3d}%", end="", flush=True)
    if sys.stdout.isatty():
        print()


def download_verified(url: str, dst: Path, *, state: WizardState,
                      expected_sha256: str | None = None, validator: Callable[[Path], object] | None = None,
                      progress_cb: Callable[[int, int], None] | None = None,
                      mirrored_size: int | None = None) -> Path:
    """Fetch exactly one URL, publishing the staged file only after validation."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dst.parent, prefix=".download-") as tmp:
        staged = Path(tmp) / dst.name
        if mirrored_size and mirrored_size > 4 << 20:
            _download_ranges(url, staged, state, mirrored_size, progress_cb)
        else:
            _download_with_progress(url, staged, state=state, progress_cb=progress_cb)
        if mirrored_size is not None and staged.stat().st_size != mirrored_size:
            raise RuntimeError(f"下载文件 {dst.name} 大小与官网清单不符。")
        if expected_sha256 is not None and _sha256_file(staged) != expected_sha256:
            raise RuntimeError(f"下载文件 {dst.name} SHA-256 校验失败，请切换镜像源后重试。")
        if validator is not None and not validator(staged):
            raise RuntimeError(f"镜像源返回的 {dst.name} 内容无效，请切换镜像源后重试。")
        staged.replace(dst)
    return dst


def _download_github_with_fallback(
    raw_url: str,
    dst: Path,
    *,
    state: WizardState,
    expected_sha256: str | None = None,
    validator: Callable[[Path], object] | None = None,
    progress_cb: Callable[[int, int], None] | None = None,
) -> Path:
    """Download a GitHub asset with automatic mirror failover and optional integrity check.

    Tries `state.mirror_mode` first; on network timeout, low-speed stall, HTTP error, invalid content,
    or SHA-256 mismatch, falls back across `MIRROR_FALLBACK_ORDER` (unless explicit proxy/custom/offline)
    and persists the working mirror so subsequent files reuse it immediately.
    """
    if state.mirror_mode == "offline":
        raise RuntimeError("离线模式下无法下载，请检查本地文件。")
    modes = candidate_mirror_modes(state, raw_url)
    last_err: Exception | None = None
    for idx, mode in enumerate(modes):
        has_fallback = idx + 1 < len(modes)
        eff_state = replace(state, mirror_mode=mode)
        tok = _TRANSFER_OPTIONS.set((FAILOVER_SOCKET_TIMEOUT_S if has_fallback else 30.0, has_fallback))
        try:
            if mode == "official":
                url, resolved_sha, mirrored_size = _resolve_official_release_asset(
                    raw_url,
                    state=eff_state,
                    expected_sha256=expected_sha256,
                )
                download_verified(
                    url,
                    dst,
                    state=eff_state,
                    expected_sha256=expected_sha256 or resolved_sha,
                    validator=validator,
                    progress_cb=progress_cb,
                    mirrored_size=mirrored_size,
                )
            else:
                url = rewrite_github_url(raw_url, mode, state.custom_mirror_prefix)
                download_verified(
                    url,
                    dst,
                    state=eff_state,
                    expected_sha256=expected_sha256,
                    validator=validator,
                    progress_cb=progress_cb,
                )
            if mode != state.mirror_mode and state.mirror_mode in modes:
                state.mirror_mode = mode
                state.save()
                print(c_yellow(f"  [自动切换镜像] 已自动切换并保存至 {mirror_status_label(state)}"))
            return dst
        except Exception as exc:
            last_err = exc
            if has_fallback:
                label = mirror_status_label(eff_state)
                print(c_yellow(f"  [镜像回退] {label} 下载 {dst.name} 失败（{exc}），自动尝试下一个源..."))
                continue
        finally:
            _TRANSFER_OPTIONS.reset(tok)
    assert last_err is not None
    raise last_err
