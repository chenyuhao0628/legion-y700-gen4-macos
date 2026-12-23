#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Executable Docs-as-Code & Pitfall-to-Guard Consistency Gate.

Turns prose documentation & pitfall ledgers into machine-checked invariants so
stale KNOWN_GOOD hashes, unindexed pitfalls, phantom test references, broken
links, version drift, or workspace<->public sync gaps fail CI/unittest loudly.

Usage:
  python3 scripts/check_docs_and_pitfalls.py                 # public repo checks (CI)
  python3 scripts/check_docs_and_pitfalls.py --workspace ..  # also audit parent workspace docs & sync
"""
from __future__ import annotations

import argparse
import ast
import re
import sys
import tomllib
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
REGISTRY_PATH = REPO_ROOT / "config/pitfall_registry.toml"

# Phrases that indicate forgotten stale TODOs / unresolved P0s in active status docs
STALE_STATUS_PHRASES = (
    "当前 P0 阻塞",
    "尚未合入",
    "内核待合入",
    "唤醒待追踪",
    "待验候选",
    "待验收候选",
    "剖析冷开机 4–5 分钟",
    "剖析冷开机 4-5 分钟",
    "冷开机 4–5 分钟耗时剖析",
    "冷开机 4-5 分钟耗时剖析",
)

PRIVACY_PATTERNS = (
    (re.compile(r"/Users/(?!Shared\b|<)[A-Za-z0-9._-]+"), "personal macOS home path"),
    (re.compile(r"\b192\.168\.\d{1,3}\.\d{1,3}\b"), "private LAN IPv4"),
    (re.compile(r"\b(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b"), "hardware MAC address"),
)


def parse_ast_symbols(py_path: Path) -> tuple[set[str], set[str]]:
    """Return (top_level_and_method_names, dbg3_chunk_keys) from a Python file."""
    tree = ast.parse(py_path.read_text(errors="replace"))
    names: set[str] = set()
    chunks: set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            names.add(node.name)
        elif isinstance(node, ast.Assign):
            for t in node.targets:
                if isinstance(t, ast.Name) and t.id == "chunks" and isinstance(node.value, ast.List):
                    for elt in node.value.elts:
                        if isinstance(elt, ast.Tuple) and len(elt.elts) == 2:
                            k = elt.elts[0]
                            if isinstance(k, ast.Constant) and isinstance(k.value, str):
                                chunks.add(k.value)
    return names, chunks


def extract_latest_experiment(exp_path: Path) -> tuple[int, str, list[str]]:
    """Extract (latest_exp_num, latest_known_good_sha8, all_earlier_shas) from EXPERIMENTS.md."""
    rows = []
    for line in exp_path.read_text(errors="replace").splitlines():
        m = re.match(r"^\|\s*(\d+)\s*\|", line)
        if m:
            num = int(m.group(1))
            shas = re.findall(r"`([0-9a-f]{8})`", line)
            is_latest_kg = ("最新 `KNOWN_GOOD`" in line) or ("Latest `KNOWN_GOOD`" in line)
            rows.append((num, shas, is_latest_kg))
    if not rows:
        return 0, "", []
    latest_num = max(r[0] for r in rows)
    latest_kg_rows = [r for r in rows if r[2]]
    latest_kg = latest_kg_rows[-1][1][0] if latest_kg_rows and latest_kg_rows[-1][1] else ""
    earlier = sorted({s for r in rows if not r[2] for s in r[1]} - {latest_kg})
    return latest_num, latest_kg, earlier


def check_guard_ref(ref: str, repo_root: Path, sym_cache: dict[Path, tuple[set[str], set[str]]]) -> str | None:
    """Validate a guard reference like 'verify_release.py::check_boot_bin' or 'tablet_selfcheck.py::chunk:THERM'."""
    if "::" not in ref:
        return f"malformed guard ref '{ref}' (expected '<file>::<symbol|chunk:KEY|token:TEXT>')"
    file_part, target = ref.split("::", 1)
    candidates = [
        repo_root / file_part,
        repo_root / "scripts" / file_part,
        repo_root / "tests" / file_part,
    ]
    fpath = next((p for p in candidates if p.is_file()), None)
    if not fpath:
        return f"guard ref '{ref}' points to missing file '{file_part}'"
    if target.startswith("token:"):
        tok = target[len("token:") :]
        if tok not in fpath.read_text(errors="replace"):
            return f"guard ref '{ref}' token '{tok}' not found in {fpath.relative_to(repo_root)}"
        return None
    if fpath not in sym_cache:
        sym_cache[fpath] = parse_ast_symbols(fpath)
    names, chunks = sym_cache[fpath]
    if target.startswith("chunk:"):
        key = target[len("chunk:") :]
        if key not in chunks:
            return f"guard ref '{ref}' live DBG3 chunk '{key}' not found in {fpath.relative_to(repo_root)}"
        return None
    if target not in names:
        return f"guard ref '{ref}' symbol '{target}' not found in {fpath.relative_to(repo_root)}"
    return None


def check_markdown_links(md_path: Path, repo_root: Path) -> list[str]:
    errors: list[str] = []
    txt = md_path.read_text(errors="replace")
    # Strip fenced code blocks so sample paths in bash snippets are ignored
    stripped = re.sub(r"```[\s\S]*?```", "", txt)
    for m in re.finditer(r"\[[^\]]+\]\(([^)#]+)(?:#[^)]*)?\)", stripped):
        href = m.group(1).strip()
        if not href or href.startswith(("http://", "https://", "mailto:", "file://", "conversation://")):
            continue
        target = (md_path.parent / href).resolve()
        if not target.exists():
            errors.append(f"{md_path.relative_to(repo_root)}: broken relative link '({href})'")
    return errors


def run_checks(repo_root: Path, workspace_root: Path | None = None) -> tuple[list[str], dict]:
    errors: list[str] = []
    stats: dict = {}

    reg_path = repo_root / "config/pitfall_registry.toml"
    if not reg_path.is_file():
        return [f"Missing pitfall registry: {reg_path}"], stats
    reg = tomllib.loads(reg_path.read_text())
    meta = reg.get("meta", {})
    pitfalls = reg.get("pitfalls", [])

    # 1. Ground-truth repo metrics
    exp_num, latest_kg, earlier_shas = extract_latest_experiment(repo_root / "docs/EXPERIMENTS.md")
    pitfall_md = (repo_root / "docs/PITFALLS.md").read_text(errors="replace")
    pitfall_ids_in_doc = [int(x) for x in re.findall(r"^## (\d+)\.\s+", pitfall_md, re.M)]
    test_names, _ = parse_ast_symbols(repo_root / "tests/test_verify_release.py")
    test_count = len([n for n in test_names if n.startswith("test_")])

    stats.update({
        "experiments": exp_num,
        "latest_known_good": latest_kg,
        "public_pitfalls": len(pitfall_ids_in_doc),
        "registered_pitfalls": len(pitfalls),
        "public_unit_tests": test_count,
    })

    if not latest_kg:
        errors.append("docs/EXPERIMENTS.md: no row marked as 'Latest `KNOWN_GOOD`'")

    # 2. Pitfall registry completeness & executable guard existence
    reg_ids = [p["id"] for p in pitfalls]
    if sorted(reg_ids) != sorted(pitfall_ids_in_doc):
        missing_reg = sorted(set(pitfall_ids_in_doc) - set(reg_ids))
        extra_reg = sorted(set(reg_ids) - set(pitfall_ids_in_doc))
        errors.append(
            f"pitfall_registry.toml out of sync with docs/PITFALLS.md: "
            f"unregistered={missing_reg}, extra={extra_reg}"
        )

    sym_cache: dict[Path, tuple[set[str], set[str]]] = {}
    for p in pitfalls:
        enf = p.get("enforcement")
        guards = p.get("guards", [])
        if enf not in ("automated_guard", "script_and_live", "operational_manual"):
            errors.append(f"pitfall #{p['id']}: invalid enforcement '{enf}'")
        if enf in ("automated_guard", "script_and_live") and not guards:
            errors.append(f"pitfall #{p['id']}: enforcement='{enf}' requires at least one executable guard ref")
        for g in guards:
            err = check_guard_ref(g, repo_root, sym_cache)
            if err:
                errors.append(f"pitfall #{p['id']}: {err}")

    # 3. Single Source of Truth for EldenKeyboard version & board.toml SIP
    kb_ver = meta.get("keyboard_version", "")
    kb_swift = (repo_root / "tools/EldenKeyboard/EldenFullKeyboard.swift").read_text(errors="replace")
    kb_sh = (repo_root / "tools/EldenKeyboard/build_elden_keyboard.sh").read_text(errors="replace")
    if f'kEldenKeyboardVersion = "{kb_ver}"' not in kb_swift:
        errors.append(f"tools/EldenKeyboard/EldenFullKeyboard.swift missing kEldenKeyboardVersion = \"{kb_ver}\"")
    if f"<string>{kb_ver}</string>" not in kb_sh:
        errors.append(f"tools/EldenKeyboard/build_elden_keyboard.sh Info.plist version != {kb_ver}")

    board_toml = (repo_root / "boards/elden/board.toml").read_text(errors="replace")
    sip_hex = meta.get("sip_expected_hex", "0x6f")
    if f"lp-sip0 = {sip_hex}" not in board_toml:
        errors.append(f"boards/elden/board.toml missing expected lp-sip0 = {sip_hex}")
    if "# DRAFT board contract" in board_toml or "TODO(stage1)" in board_toml or "TODO(stage2)" in board_toml:
        errors.append("boards/elden/board.toml still contains obsolete Stage 1/2 DRAFT/TODO markers")

    # 4. README.md / README.en.md counts, profile, KNOWN_GOOD, and broken links
    active_prof = meta.get("active_profile", "gpu_touch_wifi_usb_s4b3b_safe")
    for rel in ("README.md", "README.en.md", "docs/ARCHITECTURE.md", "docs/PITFALLS.md"):
        p = repo_root / rel
        if p.is_file():
            errors.extend(check_markdown_links(p, repo_root))

    readme_zh = (repo_root / "README.md").read_text(errors="replace")
    readme_en = (repo_root / "README.en.md").read_text(errors="replace")
    for label, txt in (("README.md", readme_zh), ("README.en.md", readme_en)):
        if active_prof not in txt:
            errors.append(f"{label}: missing active profile '{active_prof}'")
        if latest_kg and latest_kg not in txt:
            errors.append(f"{label}: missing latest KNOWN_GOOD '{latest_kg}'")
        if f"v{kb_ver}" not in txt:
            errors.append(f"{label}: missing current EldenKeyboard version 'v{kb_ver}'")
        for old_v in ("v3.1", "v3.2"):
            if old_v in txt:
                errors.append(f"{label}: stale EldenKeyboard version '{old_v}' (expected v{kb_ver})")

    # Check exact numeric claims in README.md directory tree & header
    m_exp = re.search(r"(\d+)\s*轮试验台账", readme_zh)
    if m_exp and int(m_exp.group(1)) != exp_num:
        errors.append(f"README.md claims {m_exp.group(1)} 轮试验台账, actual docs/EXPERIMENTS.md has {exp_num}")
    m_pit = re.search(r"(\d+)\s*项真机踩坑复盘", readme_zh)
    if m_pit and int(m_pit.group(1)) != len(pitfall_ids_in_doc):
        errors.append(f"README.md claims {m_pit.group(1)} 项真机踩坑复盘, actual docs/PITFALLS.md has {len(pitfall_ids_in_doc)}")
    m_tst = re.search(r"(\d+)\s*项门禁与源码补丁回归单测", readme_zh)
    if m_tst and int(m_tst.group(1)) != test_count:
        errors.append(f"README.md claims {m_tst.group(1)} 项门禁单测, actual tests/test_verify_release.py has {test_count}")

    # Check stale phrases in public docs (excluding historical experiment rows)
    for rel in ("README.md", "README.en.md", "docs/PITFALLS.md", "docs/ARCHITECTURE.md"):
        txt = (repo_root / rel).read_text(errors="replace")
        for phrase in STALE_STATUS_PHRASES:
            if phrase in txt:
                errors.append(f"{rel}: stale status marker '{phrase}'")

    # 5. Public repo privacy scan (never leak personal serials/paths/SSIDs/IPs)
    for fpath in repo_root.rglob("*"):
        if ".git" in fpath.parts or "__pycache__" in fpath.parts or not fpath.is_file():
            continue
        if fpath.suffix.lower() in {".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf"}:
            continue
        if fpath.resolve() == Path(__file__).resolve():
            continue
        txt = fpath.read_text(errors="replace")
        for pat, desc in PRIVACY_PATTERNS:
            if pat.search(txt):
                errors.append(f"PRIVACY REDLINE in {fpath.relative_to(repo_root)}: found {desc}")

    # 6. Optional parent workspace checks (HANDOVER / STAGE4 / PITFALLS_AND_LESSONS / dual-repo sync)
    if workspace_root is not None:
        ws_root = workspace_root.resolve()
        ws_exp_num, ws_kg, ws_earlier = extract_latest_experiment(ws_root / "EXPERIMENTS.md")
        if ws_kg != latest_kg or ws_exp_num != exp_num:
            errors.append(
                f"Workspace EXPERIMENTS.md (#{ws_exp_num}, {ws_kg}) drifted from public docs/EXPERIMENTS.md (#{exp_num}, {latest_kg})"
            )

        # Check KNOWN_GOOD symlink matches EXPERIMENTS.md latest KNOWN_GOOD
        kg_link = ws_root / "elden-9008/stage2b/releases/KNOWN_GOOD.BOOT.BIN"
        if kg_link.is_file():
            target_name = kg_link.resolve().parent.name
            if latest_kg and latest_kg not in target_name:
                errors.append(f"KNOWN_GOOD.BOOT.BIN symlink ({target_name}) != EXPERIMENTS.md latest KNOWN_GOOD ({latest_kg})")

        # Check PITFALLS_AND_LESSONS.md index table completeness
        ws_pit_path = ws_root / "PITFALLS_AND_LESSONS.md"
        if ws_pit_path.is_file():
            ws_pit = ws_pit_path.read_text(errors="replace")
            idx_nums = [int(x) for x in re.findall(r"^\|\s*\*{0,2}(\d+)\*{0,2}\s*\|", ws_pit, re.M)]
            detail_nums = [
                int(x)
                for x in re.findall(r"^###\s+(?:坑\s*#)?(\d+)[：:.]", ws_pit, re.M)
            ]
            # Also catch merged headers like "### 坑 #15 & #16：" and "### 坑 #20 & #21："
            for m in re.finditer(r"^###\s+坑\s*#(\d+)\s*&\s*#(\d+)", ws_pit, re.M):
                detail_nums.extend([int(m.group(1)), int(m.group(2))])
            max_detail = max(detail_nums) if detail_nums else 0
            if idx_nums and max(idx_nums) < max_detail:
                errors.append(
                    f"PITFALLS_AND_LESSONS.md index table stops at #{max(idx_nums)} but detail sections reach #{max_detail}"
                )
            m_hdr = re.search(r"全量踩坑索引总表（(\d+)\s*项", ws_pit)
            if m_hdr and idx_nums and int(m_hdr.group(1)) != len(idx_nums):
                errors.append(
                    f"PITFALLS_AND_LESSONS.md header claims {m_hdr.group(1)} 项, but index table has {len(idx_nums)} rows"
                )

        # Check workspace active docs for stale status & contradictory "最新 KNOWN_GOOD"
        for ws_doc_name in ("ELDEN_MACOS_HANDOVER.md", "STAGE4_PLAN_AND_GATES.md", "PITFALLS_AND_LESSONS.md"):
            p = ws_root / ws_doc_name
            if not p.is_file():
                continue
            txt = p.read_text(errors="replace")
            for phrase in STALE_STATUS_PHRASES:
                if phrase in txt:
                    errors.append(f"{ws_doc_name}: stale status marker '{phrase}'")
            # Check any "最新 KNOWN_GOOD ... <8-hex>" points to latest_kg
            for m in re.finditer(r"最新[\s*`]*KNOWN_GOOD[\s*`:：]{0,20}`?([0-9a-f]{8})`?", txt):
                found_sha = m.group(1)
                if latest_kg and found_sha != latest_kg:
                    errors.append(
                        f"{ws_doc_name}: claims latest KNOWN_GOOD is '{found_sha}' (expected '{latest_kg}')"
                    )
            if ws_doc_name == "ELDEN_MACOS_HANDOVER.md" and "--restore-gpt" in txt:
                ws_restore = (ws_root / "elden-9008/scripts/restore_android_boot.sh").read_text(errors="replace")
                if "--restore-gpt" not in ws_restore:
                    errors.append("ELDEN_MACOS_HANDOVER.md documents --restore-gpt, but elden-9008/scripts/restore_android_boot.sh lacks it")

        # Dual-repo patch & EldenKeyboard parity
        ws_patch = ws_root / "elden-9008/patches/z2_elden_v0.14.0.patch"
        pub_patch = repo_root / "patches/onepluspad-2pro-macos-v0.14.0-elden.patch"
        if ws_patch.is_file() and pub_patch.is_file():
            if ws_patch.read_text(errors="replace") != pub_patch.read_text(errors="replace"):
                errors.append("DRIFT: elden-9008/patches/z2_elden_v0.14.0.patch != public patches/onepluspad-2pro-macos-v0.14.0-elden.patch")

        for rel_ws, rel_pub in (
            ("elden-9008/tools/EldenKeyboard/EldenFullKeyboard.swift", "tools/EldenKeyboard/EldenFullKeyboard.swift"),
            ("elden-9008/tools/EldenKeyboard/build_elden_keyboard.sh", "tools/EldenKeyboard/build_elden_keyboard.sh"),
            ("elden-9008/tools/EldenStatus/EldenStatus.swift", "tools/EldenStatus/EldenStatus.swift"),
            ("elden-9008/scripts/elden_powerkey_sleep.c", "scripts/elden_powerkey_sleep.c"),
        ):
            pw, pp = ws_root / rel_ws, repo_root / rel_pub
            if not pw.is_file() or not pp.is_file():
                errors.append(f"DRIFT: missing pair {rel_ws} <-> {rel_pub}")
            elif pw.read_text(errors="replace") != pp.read_text(errors="replace"):
                errors.append(f"DRIFT: {rel_ws} differs from public {rel_pub}")

    return errors, stats


def main() -> int:
    ap = argparse.ArgumentParser(description="Docs-as-Code & Pitfall-to-Guard Consistency Gate")
    ap.add_argument("--repo", type=Path, default=REPO_ROOT, help="Path to public repo root")
    ap.add_argument("--workspace", type=Path, default=None, help="Optional parent workspace root for dual-repo checks")
    args = ap.parse_args()

    errors, stats = run_checks(args.repo.resolve(), args.workspace)
    print(
        f"=== DOCS & PITFALL REGISTRY GATE ===\n"
        f"  Experiments: #{stats.get('experiments')} | Latest KNOWN_GOOD: {stats.get('latest_known_good')}\n"
        f"  Pitfalls   : {stats.get('registered_pitfalls')}/{stats.get('public_pitfalls')} registered | Unit tests: {stats.get('public_unit_tests')}"
    )
    if errors:
        for e in errors:
            print(f"  [FAIL] {e}")
        print(f"RESULT: FAIL ❌ ({len(errors)} violation(s))")
        return 1
    print("RESULT: PASS ✅ (all pitfall guards, doc facts, links, and sync invariants verified)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
