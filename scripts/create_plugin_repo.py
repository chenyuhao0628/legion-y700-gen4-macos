#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Create a standalone GitHub plugin repository with a local, pinned packer."""
import argparse
import json
import re
import shutil
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def create(repository: str, dest: Path) -> None:
    plugin_id = "io.github." + repository.lower().replace("/", ".")
    if (not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+", repository)
            or ".." in plugin_id or plugin_id.endswith(".") or len(plugin_id) > 128):
        raise ValueError("Invalid owner/repository for Elden plugin ID")
    shutil.copytree(ROOT / "plugins/template", dest)
    shutil.copyfile(ROOT / "scripts/pack_eldenpack.py", dest / "pack_eldenpack.py")
    for filename in ["manifest.json", "theme.json"]:
        path = dest / "plugin" / filename
        data = json.loads(path.read_text(encoding="utf-8"))
        data["id"] = plugin_id
        if filename == "manifest.json":
            data["author"] = repository.split("/")[0]
        path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repository", metavar="OWNER/REPO")
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    create(args.repository, args.dest)
