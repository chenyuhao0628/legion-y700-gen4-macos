# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Single-source transfers for the tablet. Desktop wizard failover stays independent."""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re
import sys
import urllib.parse
import urllib.request
from typing import Callable, TypeVar

from . import network, releases
from .state import WizardState

T = TypeVar("T")


class DownloadFailure(RuntimeError):
    def __init__(self, mode: str, cause: Exception):
        self.mode = mode
        super().__init__(str(cause))


def confirm_switch(mode: str, other: str, error: Exception) -> bool:
    if not sys.stdin.isatty():
        return False
    labels = {"direct": "GitHub 直连", "official": "官网镜像", "ghproxy_org": "gh-proxy.org"}
    print(f"{labels.get(mode, mode)}下载失败（{error}）。是否切换到{labels.get(other, other)}重试？[y/N] ",
          end="", file=sys.stderr, flush=True)
    return sys.stdin.readline().strip().lower() in ("y", "yes", "是")


def with_consent(state: WizardState, operation: Callable[[], T], *, dependency: bool = False) -> T:
    """Retry only the failed transfer, once. Never retry assembly or writes."""
    mode = state.mirror_mode
    if dependency:
        other = "ghproxy_org" if mode in ("direct", "official") else "direct"
    else:
        other = "direct" if mode == "official" else "official"
    try:
        return operation()
    except (PermissionError, FileNotFoundError, IsADirectoryError):
        raise
    except Exception as exc:
        if mode == "offline" or not confirm_switch(mode, other, exc):
            raise DownloadFailure(mode, exc) from exc
    state.mirror_mode = other
    try:
        return operation()
    except Exception as exc:
        state.mirror_mode = mode
        raise DownloadFailure(other, exc) from exc
    finally:
        if dependency:
            state.mirror_mode = mode


class TabletDownloads:
    def __init__(self, tag: str | None):
        self.tag = tag or "latest"
        self.assets: dict[str, dict] | None = None

    def resolve(self, state: WizardState, name: str, expected: str | None = None) -> tuple[str, str | None]:
        if state.mirror_mode != "official":
            raw = network._release_download_url(self.tag, name)
            return network.rewrite_github_url(raw, state.mirror_mode, state.custom_mirror_prefix), expected
        if self.assets is None:
            with network._build_url_opener(state).open(network.OFFICIAL_INDEX, timeout=15) as response:
                latest = json.loads(response.read(4 << 20))["releases"][0]
            tag = latest["tag"]
            if not re.fullmatch(r"v[0-9]+(?:\.[0-9]+)*-elden", tag) or self.tag not in ("latest", tag):
                raise ValueError("官网镜像尚未同步指定版本。")
            self.tag = tag
            self.assets = {a["name"]: a for a in latest["assets"]}
        asset = self.assets.get(name, {})
        sha = asset.get("sha256") or ""
        path = f"/downloads/{self.tag}/{sha}/{name}"
        if (name not in releases.PREBUILT_REQUIRED_FILES or not re.fullmatch("[0-9a-f]{64}", sha)
                or asset.get("path") != path or expected and sha != expected):
            raise ValueError(f"官网镜像缺少 {name} 或校验值与发布清单不符。")
        return network.OFFICIAL_SITE + path, sha

    def metadata(self, state: WizardState) -> tuple[str, str, dict, dict]:
        opener = network._build_url_opener(state)
        url, sha = self.resolve(state, "PREBUILT-SHA256SUMS")
        with opener.open(urllib.request.Request(url, headers={"User-Agent": "elden-self-update/1.0"}),
                         timeout=15) as response:
            body = response.read(32768)
        digest = hashlib.sha256(body).hexdigest()
        if sha and digest != sha:
            raise ValueError("官网镜像校验清单摘要不符。")
        expected = releases.parse_prebuilt_sums(body.decode("utf-8"))
        manifest = "prebuilt-manifest.json"
        target, sha = self.resolve(state, manifest, expected[manifest])
        with opener.open(target, timeout=15) as response:
            data = response.read(65536)
        if hashlib.sha256(data).hexdigest() != sha:
            raise ValueError("系统更新清单与下载源不一致，请重试。")
        remote = json.loads(data)
        if not isinstance(remote, dict) or (self.tag != "latest" and remote.get("release_tag", self.tag) != self.tag):
            raise ValueError("系统更新清单版本不一致。")
        return url, digest, expected, remote

    def download(self, raw_url: str, dst: Path, *, state: WizardState,
                 expected_sha256: str | None = None, validator: Callable[[Path], bool] | None = None) -> Path:
        # The GitHub API may have pinned a release after this client was created.
        match = re.search(r"/releases/download/([^/]+)/", urllib.parse.urlsplit(raw_url).path)
        if self.tag == "latest" and match:
            self.tag = match[1]

        sha = expected_sha256

        def attempt() -> Path:
            nonlocal sha
            size = None
            if state.mirror_mode == "official":
                url, resolved = self.resolve(state, dst.name, expected_sha256)
                if sha is None:
                    sha = resolved  # Keep the index digest if the user retries via GitHub.
                size = self.assets[dst.name].get("size") if self.assets else None
                if size is not None and (not isinstance(size, int) or not 0 < size <= 2 << 30):
                    raise ValueError("官网镜像文件大小异常。")
            else:
                url = network.rewrite_github_url(raw_url, state.mirror_mode, state.custom_mirror_prefix)
            return network.download_verified(url, dst, state=state, expected_sha256=sha,
                                             validator=validator, mirrored_size=size)
        return with_consent(state, attempt)


def download_dependency(raw_url: str, dst: Path, *, state: WizardState, validator: Callable[[Path], bool]) -> Path:
    # The site only mirrors project releases, not third-party source archives.
    def attempt() -> Path:
        url = network.rewrite_github_url(raw_url, state.mirror_mode, state.custom_mirror_prefix)
        return network.download_verified(url, dst, state=state, validator=validator)
    return with_consent(state, attempt, dependency=True)
