# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Locate built companion tools and synchronize them to the selected tablet."""
from __future__ import annotations

from pathlib import Path

from .state import REPO_ROOT


def status_app() -> Path | None:
    root = REPO_ROOT / "tools/EldenStatus"
    for app in (root / "EldenStatus.app", root / "build/EldenStatus.app"):
        if (app / "Contents/MacOS/EldenStatus").is_file():
            return app
    return None


def sync_status(host: str, *, run, dry_run: bool) -> None:
    app = status_app()
    if app is None:
        if not dry_run:
            raise FileNotFoundError("找不到 EldenStatus.app，请从解压后的 macOS Toolkit 运行向导，或先编译状态中心。")
        app = REPO_ROOT / "tools/EldenStatus/build/EldenStatus.app"
    run(["rsync", "-ac", "--delete", f"{app}/", f"{host}:/Applications/EldenStatus.app/"], dry_run=dry_run)
    # Seal-resign with the tablet's local signing identity (if present) and kickstart the host so
    # direct status syncs never silently drop TCC Accessibility grants (Stage 2).
    resign_cmd = (
        "APP=/Applications/EldenStatus.app; "
        "CERT=$(security find-identity -v -p codesigning 2>/dev/null "
        "| awk '/\"Elden Local Code Signing\"/{print $2; exit}'); "
        "if [ -n \"$CERT\" ]; then "
        "for h in \"$APP\"/Contents/Helpers/*; do [ -x \"$h\" ] && codesign --force --sign \"$CERT\" \"$h\"; done; "
        "codesign --force --sign \"$CERT\" \"$APP\"; "
        "fi; "
        "launchctl kickstart -k \"gui/$(id -u)/org.elden.EldenStatus\" 2>/dev/null || true"
    )
    run(["ssh", host, resign_cmd], dry_run=dry_run)


def open_toolkit_menu(host: str, *, run, dry_run: bool) -> None:
    destination = "EldenToolkit"
    run(["rsync", "-ac", "--delete", "elden.py", "tools", "scripts", "boards", "patches", "config", f"{host}:{destination}/"],
        cwd=REPO_ROOT, dry_run=dry_run)
    run(["ssh", "-t", host, f"bash {destination}/tools/install_elden_toolkit.sh"], dry_run=dry_run)
