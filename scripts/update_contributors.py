#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Render and update CONTRIBUTORS.md from config/contributors.toml.

Usage:
  python3 scripts/update_contributors.py               # render CONTRIBUTORS.md
  python3 scripts/update_contributors.py --check       # verify CONTRIBUTORS.md is in sync
  python3 scripts/update_contributors.py --add \\
      --github <user> --role <role> --summary "<text>" [--ref "#34"]
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_TOML = REPO_ROOT / "config/contributors.toml"
DEFAULT_MD = REPO_ROOT / "CONTRIBUTORS.md"

GITHUB_USER_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$")
REF_RE = re.compile(r"^(?:#[1-9][0-9]*)?$")

ROLE_META: dict[str, tuple[str, str]] = {
    "code": ("💻", "代码与驱动 / Code"),
    "hw-test": ("🧪", "实机验证 / HW Test"),
    "dossier": ("🔍", "机型体检 / Dossier"),
    "docs": ("📖", "文档向导 / Docs"),
    "security": ("🛡️", "安全门禁 / Security"),
}
ROLE_ORDER = tuple(ROLE_META.keys())


def toml_quote(value: str) -> str:
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\r", " ")
        .replace("\n", " ")
        .replace("\t", " ")
    )
    return f'"{escaped}"'


def md_cell(value: str) -> str:
    return value.replace("|", "\\|").replace("\r", " ").replace("\n", " ").strip()


def validate_data(data: dict) -> list[str]:
    errs: list[str] = []
    meta = data.get("meta")
    if not isinstance(meta, dict):
        errs.append("Missing [meta] table")
        return errs
    if meta.get("schema_version") != 1:
        errs.append(f"Unsupported schema_version: {meta.get('schema_version')!r}")
    repo = str(meta.get("repo", "")).strip()
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
        errs.append(f"Invalid meta.repo: {repo!r}")

    entries = data.get("contributors")
    if not isinstance(entries, list):
        errs.append("Missing [[contributors]] list")
        return errs

    seen: set[str] = set()
    for idx, entry in enumerate(entries, 1):
        user = str(entry.get("github", "")).strip()
        name = str(entry.get("name", "")).strip()
        if user:
            if not GITHUB_USER_RE.fullmatch(user):
                errs.append(f"contributors[{idx}]: invalid GitHub username {user!r}")
            ident = user
        elif name:
            if len(name) > 80 or any(ord(ch) < 32 or ord(ch) == 127 for ch in name):
                errs.append(f"contributors[{idx}]: invalid contributor name {name!r}")
            ident = name
        else:
            errs.append(f"contributors[{idx}]: must provide 'github' or 'name'")
            ident = f"#{idx}"
        key = ident.lower()
        if key in seen:
            errs.append(f"contributors[{idx}]: duplicate contributor identifier {ident!r}")
        seen.add(key)

        roles = entry.get("roles", [])
        if not isinstance(roles, list) or not roles:
            errs.append(f"contributors[{idx}] ({ident}): roles must be a non-empty list")
        else:
            for r in roles:
                if r not in ROLE_META:
                    errs.append(f"contributors[{idx}] ({ident}): unknown role {r!r}")

        highlights = entry.get("highlights", [])
        if not isinstance(highlights, list) or not highlights:
            errs.append(f"contributors[{idx}] ({ident}): highlights must be a non-empty list")
        else:
            for h_idx, h in enumerate(highlights, 1):
                summary = str(h.get("summary", "")).strip()
                ref = str(h.get("ref", "")).strip()
                if not summary:
                    errs.append(f"contributors[{idx}] ({ident}).highlights[{h_idx}]: empty summary")
                if not REF_RE.fullmatch(ref):
                    errs.append(f"contributors[{idx}] ({ident}).highlights[{h_idx}]: invalid ref {ref!r}")
    return errs


def serialize_toml(data: dict) -> str:
    meta = data["meta"]
    lines = [
        "# SPDX-License-Identifier: BSD-2-Clause-Patent",
        "# Structured Contributors Registry for Lenovo Legion Y700 Gen 4 (TB322FC / elden).",
        "# Single source of truth rendered into CONTRIBUTORS.md by scripts/update_contributors.py.",
        "#",
        "# Supported roles:",
        "# - code     : Code, kernel drivers, patches & companion tools",
        "# - hw-test  : Real-hardware verification, soak & regression testing",
        "# - dossier  : SKU / ZUXOS / cross-gen read-only hardware dossiers",
        "# - docs     : Documentation, installation guides & community troubleshooting",
        "# - security : Safety gates, compliance checks & release hardening",
        "#",
        "# Maintainers can append entries automatically from any Issue/PR via:",
        "#   /credit @username <role> <short summary>",
        "",
        "[meta]",
        f"schema_version = {int(meta['schema_version'])}",
        f"repo = {toml_quote(str(meta['repo']))}",
        "",
    ]
    for entry in data["contributors"]:
        roles_str = ", ".join(toml_quote(r) for r in entry["roles"])
        lines.append("[[contributors]]")
        if entry.get("github"):
            lines.append(f"github = {toml_quote(entry['github'])}")
        if entry.get("name"):
            lines.append(f"name = {toml_quote(entry['name'])}")
        lines.append(f"roles = [{roles_str}]")
        lines.append("highlights = [")
        for h in entry["highlights"]:
            summary = toml_quote(str(h["summary"]).strip())
            ref = toml_quote(str(h.get("ref", "")).strip())
            lines.append(f"  {{ summary = {summary}, ref = {ref} }},")
        lines.append("]")
        lines.append("")
    return "\n".join(lines)


def render_markdown(data: dict) -> str:
    repo = data["meta"]["repo"]
    repo_url = f"https://github.com/{repo}"
    board_url = "https://github.com/users/chenyuhao0628/projects/1"

    lines = [
        "<!-- AUTO-GENERATED from config/contributors.toml by scripts/update_contributors.py. Do not edit manually. -->",
        "",
        "# Contributors / 贡献者荣誉墙",
        "",
        "感谢每一位为 **联想拯救者 Y700 四代（`TB322FC` / `elden`）原生 macOS** 贡献代码、实机验证、机型体检与文档的同学！  ",
        "Thank you to everyone contributing code, real-hardware verification, device dossiers, and documentation!",
        "",
        "> 💡 **如何上墙留名 / How to Get Listed**  ",
        f"> 无论是提交代码 PR、在 [Spec 任务看板]({board_url}) 认领并完成实机验证（如 TF 卡压测、DP 音频测试、安装器实测），还是提交 12+256 / 16+1TB / 跨代只读体检报告与文档改进，都可以留名！  ",
        "> 维护者在对应 Issue / PR 评论 `/credit @用户名 <角色> <贡献简述>` 即可自动更新本页。其他贡献者的 PR 合并到 main 后，也会自动登记作者。此外，也欢迎直接提 PR 编辑 [`config/contributors.toml`](config/contributors.toml) 并运行 `python3 scripts/update_contributors.py`。",
        "",
        "### 贡献徽章说明 / Role Legend",
        "",
        " · ".join(f"{icon} `{role}`（{label}）" for role, (icon, label) in ROLE_META.items()),
        "",
        "---",
        "",
        "## Hall of Fame / 社区贡献名录",
        "",
        "| 头像 | 贡献者 / Contributor | 贡献类型 / Roles | 代表贡献 / Highlights |",
        "| :---: | --- | --- | --- |",
    ]

    for entry in data["contributors"]:
        user = str(entry.get("github", "")).strip()
        if user:
            avatar = f'<a href="https://github.com/{user}"><img src="https://github.com/{user}.png?size=64" width="40" height="40" alt="@{user}" /></a>'
            profile = f"[@{user}](https://github.com/{user})"
        else:
            display = md_cell(str(entry["name"]))
            avatar = "👤"
            profile = f"`{display}`"
        ordered_roles = sorted(entry["roles"], key=lambda r: ROLE_ORDER.index(r))
        badges = " ".join(f"{ROLE_META[r][0]} `{r}`" for r in ordered_roles)
        hl_parts: list[str] = []
        for h in entry["highlights"]:
            summary = md_cell(str(h["summary"]))
            ref = str(h.get("ref", "")).strip()
            if ref.startswith("#"):
                num = ref[1:]
                hl_parts.append(f"{summary} ([{ref}]({repo_url}/issues/{num}))")
            else:
                hl_parts.append(summary)
        highlights_cell = "<br/>".join(hl_parts)
        lines.append(f"| {avatar} | {profile} | {badges} | {highlights_cell} |")

    avatar_wall = "\n".join(
        f'  <a href="https://github.com/{entry["github"]}" title="@{entry["github"]}">'
        f'<img src="https://github.com/{entry["github"]}.png?size=112" width="56" height="56" alt="@{entry["github"]}" /></a>'
        for entry in data["contributors"]
        if entry.get("github")
    )
    lines.extend([
        "",
        "---",
        "",
        "## Contributors Wall / 贡献者头像墙",
        "",
        "<p>",
        avatar_wall,
        "</p>",
        "",
        f"<sub>以上名录与头像墙由 [`config/contributors.toml`](config/contributors.toml) 通过 [`scripts/update_contributors.py`](scripts/update_contributors.py) 自动生成 · [查看 GitHub 完整提交统计 / GitHub Contributors Graph]({repo_url}/graphs/contributors)。</sub>",
        "",
    ])
    return "\n".join(lines)


def add_credit(data: dict, github_user: str, role: str, summary: str, ref: str) -> bool:
    user = github_user.strip().lstrip("@")
    role = role.strip().lower()
    summary = re.sub(r"\s+", " ", summary.strip())
    ref = ref.strip()
    if ref and not ref.startswith("#") and ref.isdigit():
        ref = f"#{ref}"

    if not GITHUB_USER_RE.fullmatch(user):
        raise ValueError(f"Invalid GitHub username: {user!r}")
    if role not in ROLE_META:
        raise ValueError(f"Unsupported role {role!r}; choose from {', '.join(ROLE_ORDER)}")
    if not summary:
        raise ValueError("Summary cannot be empty")
    if len(summary) > 240:
        raise ValueError("Summary must be <= 240 characters")
    if not REF_RE.fullmatch(ref):
        raise ValueError(f"Invalid ref {ref!r}; expected empty or '#<number>'")

    contributors = data["contributors"]
    existing = next((c for c in contributors if str(c.get("github", "")).lower() == user.lower()), None)
    changed = False

    if existing is None:
        contributors.append({
            "github": user,
            "roles": [role],
            "highlights": [{"summary": summary, "ref": ref}],
        })
        return True

    if role not in existing["roles"]:
        existing["roles"].append(role)
        existing["roles"].sort(key=lambda r: ROLE_ORDER.index(r))
        changed = True

    dup = any(
        str(h.get("summary", "")).strip() == summary and str(h.get("ref", "")).strip() == ref
        for h in existing["highlights"]
    )
    if not dup:
        existing["highlights"].append({"summary": summary, "ref": ref})
        changed = True
    return changed


def role_for_changed_files(files: list[dict], changed_files: int | None = None) -> str:
    """Classify a PR as docs only when every changed path is documentation."""
    if not files or (changed_files is not None and changed_files != len(files)):
        return "code"
    for item in files:
        paths = [item["filename"]]
        if item.get("previous_filename"):
            paths.append(item["previous_filename"])
        for path in paths:
            if not (path.startswith("docs/") or path.endswith(".md")):
                return "code"
    return "docs"


def add_merged_pr_credit(
    data: dict,
    github_user: str,
    title: str,
    ref: str,
    files: list[dict],
    changed_files: int | None = None,
) -> bool:
    user = github_user.strip().lstrip("@")
    ref = ref.strip().lstrip("#")
    if not ref.isdigit() or int(ref) < 1:
        raise ValueError(f"Invalid pull request number: {ref!r}")
    ref = f"#{int(ref)}"
    existing = next((c for c in data["contributors"] if str(c.get("github", "")).lower() == user.lower()), None)
    if existing and any(str(h.get("ref", "")).strip() == ref for h in existing["highlights"]):
        return False

    # TOML does not allow unescaped control characters.
    summary = "".join(" " if ord(ch) < 32 or ord(ch) == 127 else ch for ch in title)
    summary = re.sub(r"\s+", " ", summary).strip() or f"PR {ref}"
    if len(summary) > 240:
        summary = summary[:239].rstrip() + "…"
    return add_credit(data, user, role_for_changed_files(files, changed_files), summary, ref)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Render or update CONTRIBUTORS.md from config/contributors.toml")
    parser.add_argument("--toml", type=Path, default=DEFAULT_TOML, help="Path to contributors.toml")
    parser.add_argument("--md", type=Path, default=DEFAULT_MD, help="Path to output CONTRIBUTORS.md")
    parser.add_argument("--check", action="store_true", help="Fail if CONTRIBUTORS.md is out of sync")
    parser.add_argument("--add", action="store_true", help="Add or update a contributor entry")
    parser.add_argument("--github", default="", help="GitHub username (with --add)")
    parser.add_argument("--role", default="", help=f"Role: {', '.join(ROLE_ORDER)} (with --add)")
    parser.add_argument("--summary", default="", help="Short highlight summary (with --add)")
    parser.add_argument("--ref", default="", help="Optional issue/PR ref like '#34' (with --add)")
    parser.add_argument(
        "--merged-pr",
        action="store_true",
        help="Credit a merged PR unless this contributor already has its ref",
    )
    parser.add_argument("--changed-files", type=Path, help="JSON list of PR files (with --merged-pr)")
    parser.add_argument("--changed-files-count", type=int, help="Expected number of PR files (with --merged-pr)")
    args = parser.parse_args(argv)
    if args.add and args.merged_pr:
        parser.error("--add and --merged-pr are mutually exclusive")

    data = tomllib.loads(args.toml.read_text(encoding="utf-8"))
    errs = validate_data(data)
    if errs:
        for e in errs:
            print(f"[ERROR] {e}", file=sys.stderr)
        return 1

    if args.add:
        try:
            changed = add_credit(data, args.github, args.role, args.summary, args.ref)
        except ValueError as exc:
            print(f"[ERROR] {exc}", file=sys.stderr)
            return 2
        errs = validate_data(data)
        if errs:
            for e in errs:
                print(f"[ERROR] {e}", file=sys.stderr)
            return 1
        args.toml.write_text(serialize_toml(data), encoding="utf-8")
        args.md.write_text(render_markdown(data), encoding="utf-8")
        print(f"OK: {'updated' if changed else 'unchanged'} @{args.github.lstrip('@')} -> {args.md.name}")
        return 0

    if args.merged_pr:
        try:
            if args.changed_files is None:
                raise ValueError("--merged-pr requires --changed-files")
            files = json.loads(args.changed_files.read_text(encoding="utf-8"))
            changed = add_merged_pr_credit(
                data, args.github, args.summary, args.ref, files, args.changed_files_count
            )
        except ValueError as exc:
            print(f"[ERROR] {exc}", file=sys.stderr)
            return 2
        errs = validate_data(data)
        if errs:
            for e in errs:
                print(f"[ERROR] {e}", file=sys.stderr)
            return 1
        if changed:
            args.toml.write_text(serialize_toml(data), encoding="utf-8")
            args.md.write_text(render_markdown(data), encoding="utf-8")
        print(f"OK: {'updated' if changed else 'unchanged'} @{args.github.lstrip('@')} -> {args.md.name}")
        return 0

    rendered = render_markdown(data)
    if args.check:
        if not args.md.is_file():
            print(f"[FAIL] Missing {args.md}", file=sys.stderr)
            return 1
        current = args.md.read_text(encoding="utf-8")
        if current != rendered:
            print(
                f"[FAIL] {args.md.name} is out of sync with {args.toml.name}. "
                "Run: python3 scripts/update_contributors.py",
                file=sys.stderr,
            )
            return 1
        print(f"PASS: {args.md.name} matches {args.toml.name} ({len(data['contributors'])} contributors)")
        return 0

    args.md.write_text(rendered, encoding="utf-8")
    print(f"Rendered {args.md} ({len(data['contributors'])} contributors)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
