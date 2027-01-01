#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Executable Structured-Spec & Pitfall-to-Guard Consistency Gate.

Validates the lean single-source-of-truth layout:
- config/experiments.jsonl (machine-readable bring-up ledger)
- config/pitfall_registry.toml (100% mapped to executable code guards/tests)
- boards/elden/board.toml, config/elden_config.toml, tools/EldenKeyboard version parity
- User-facing README.md / README.en.md + docs/DEVELOPERS.md links, active milestone, and bloat budget
- Strict privacy redline scan (zero personal paths, serials, SSIDs, or LAN IPs)
- Optional --workspace checks: elden_state.toml, lean AGENTS.md bloat cap, KNOWN_GOOD symlink, and dual-repo parity.

Usage:
  python3 scripts/check_docs_and_pitfalls.py                 # public repo checks (CI)
  python3 scripts/check_docs_and_pitfalls.py --workspace ..  # also audit parent workspace state & sync
"""
from __future__ import annotations

import argparse
import ast
import hashlib
import json
import re
import sys
import tomllib
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
REGISTRY_PATH = REPO_ROOT / "config/pitfall_registry.toml"
EXPERIMENTS_PATH = REPO_ROOT / "config/experiments.jsonl"

# Anti-bloat caps so prose never silently grows back into multi-10KB context bloat
MAX_README_ZH_BYTES = 20_000
MAX_README_EN_BYTES = 20_000
MAX_DEVELOPERS_MD_BYTES = 6_000
MAX_AGENTS_MD_BYTES = 4_000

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

# Generic privacy redline patterns (zero personal plaintext stored in public repo)
PRIVACY_GENERIC_PATTERNS = (
    (re.compile(r"/Users/(?!Shared\b|<)[A-Za-z0-9._-]+"), "personal macOS home path '/Users/<user>'"),
    (re.compile(r"\b192\.168\.\d{1,3}\.\d{1,3}\b"), "private LAN IPv4 '192.168.x.x'"),
    (re.compile(r"\b(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b"), "hardware MAC address"),
)

# One-way SHA-256[:16] token redlines (prevents leaking personal paths/serials/SSIDs/IPs without storing plaintext)
PRIVACY_TOKEN_SHA256_PREFIXES = frozenset({
    "3f72dd5fd465acf5",
    "543149e757b700e3",
    "504b4a8826906b08",
    "95a16753db1366bf",
    "032592ba89cd18ab",
    "6eb0e395a2eb11c2",
})
MAC_ALLOWLIST = frozenset({
    "00:00:00:00:00:00",
    "ff:ff:ff:ff:ff:ff",
    "02:50:49:41:4e:01",
    "02:50:49:41:4e:02",
    "02:50:49:41:4e:03",
})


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


def parse_experiments_jsonl(path: Path) -> tuple[int, str, list[str]]:
    """Validate config/experiments.jsonl and return (latest_id, latest_known_good_sha8, schema_errors)."""
    errs: list[str] = []
    if not path.is_file():
        return 0, "", [f"Missing structured experiment ledger: {path}"]
    rows: list[dict] = []
    valid_statuses = {"known_good", "prior_known_good", "pass", "warn", "fail"}
    for lineno, raw in enumerate(path.read_text(errors="replace").splitlines(), 1):
        if not raw.strip():
            continue
        try:
            rec = json.loads(raw)
        except json.JSONDecodeError as exc:
            errs.append(f"experiments.jsonl:{lineno}: invalid JSON: {exc}")
            continue
        for req in ("id", "date", "artifact", "sha8", "status", "title", "result"):
            if req not in rec:
                errs.append(f"experiments.jsonl:{lineno}: missing required key '{req}'")
        if rec.get("status") not in valid_statuses:
            errs.append(f"experiments.jsonl:{lineno}: invalid status '{rec.get('status')}'")
        if not re.fullmatch(r"[0-9a-f]{8}", str(rec.get("sha8", ""))):
            errs.append(f"experiments.jsonl:{lineno}: invalid 8-hex sha8 '{rec.get('sha8')}'")
        if str(rec.get("result", "")).endswith("..."):
            errs.append(f"experiments.jsonl:{lineno}: truncated result ending with '...'")
        t = str(rec.get("title", ""))
        if t.count("(") != t.count(")") or t.count("（") != t.count("）"):
            errs.append(f"experiments.jsonl:{lineno}: unclosed parenthesis in title '{t}'")
        rows.append(rec)

    if not rows:
        return 0, "", errs + ["experiments.jsonl: empty ledger"]

    ids = [int(r["id"]) for r in rows]
    expected_ids = list(range(1, len(rows) + 1))
    if ids != expected_ids:
        errs.append(f"experiments.jsonl: non-contiguous ids (got {ids[:3]}..{ids[-3:]}, expected 1..{len(rows)})")

    kg_rows = [r for r in rows if r.get("status") == "known_good"]
    if len(kg_rows) != 1:
        errs.append(f"experiments.jsonl: expected exactly 1 status='known_good' row, found {len(kg_rows)}")
    latest_kg = kg_rows[-1]["sha8"] if kg_rows else ""
    return max(ids), latest_kg, errs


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
    if target.startswith("suite:"):
        suite = target[len("suite:") :]
        if not re.search(rf"^\s*run_(?:cxx|cxx_noleak|c)\s+{re.escape(suite)}\b", fpath.read_text(errors="replace"), re.M):
            return f"guard ref '{ref}' C/C++ host suite '{suite}' not registered in {fpath.relative_to(repo_root)}"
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
    stripped = re.sub(r"```[\s\S]*?```", "", txt)
    patterns = (
        re.compile(r"\[[^\]]+\]\(([^)#]+)(?:#[^)]*)?\)"),
        re.compile(r'(?:src|href)="([^"#]+)(?:#[^"]*)?"'),
    )
    for pat in patterns:
        for m in pat.finditer(stripped):
            href = m.group(1).strip()
            if not href or href.startswith(("http://", "https://", "mailto:", "file://", "conversation://")):
                continue
            target = (md_path.parent / href).resolve()
            if not target.exists():
                errors.append(f"{md_path.relative_to(repo_root)}: broken relative link/asset '{href}'")
    return errors


def collect_script_cli_flags(repo_root: Path) -> dict[str, set[str]]:
    """Extract real CLI --flags from scripts/*.py (argparse) and scripts/*.sh (case options)."""
    flags_map: dict[str, set[str]] = {}
    scripts_dir = repo_root / "scripts"
    if not scripts_dir.is_dir():
        return flags_map
    for p in scripts_dir.rglob("*"):
        if not p.is_file() or p.suffix not in (".py", ".sh"):
            continue
        rel = str(p.relative_to(repo_root))
        txt = p.read_text(errors="replace")
        if p.suffix == ".sh":
            delegate = re.search(r'^exec python3 "\$SCRIPT_DIR/([\w.-]+\.py)" "\$@"$', txt, re.M)
            if delegate:
                txt = p.with_name(delegate[1]).read_text(errors="replace")
        py_flags = set(re.findall(r'add_argument\([^)]*?["\'](--[a-zA-Z0-9_-]+)["\']', txt))
        sh_flags = set(re.findall(r'(?:^|\||\s)(--[a-zA-Z0-9_-]+)\)', txt, re.M))
        flags_map[rel] = py_flags | sh_flags | {"--help"}
    return flags_map


def check_markdown_cli_flags(md_path: Path, repo_root: Path, script_flags: dict[str, set[str]]) -> list[str]:
    """Ensure every CLI --flag referenced for scripts/*.{py,sh} in docs actually exists in that script."""
    errors: list[str] = []
    txt = md_path.read_text(errors="replace")
    for lineno, line in enumerate(txt.splitlines(), 1):
        for m in re.finditer(r'(?:\./)?(scripts/[A-Za-z0-9_./-]+\.(?:py|sh))([^\n`|;&]*)', line):
            sc, rest = m.group(1), m.group(2)
            if sc not in script_flags:
                errors.append(f"{md_path.relative_to(repo_root)}:{lineno}: references missing script '{sc}'")
                continue
            used = re.findall(r'--[a-zA-Z0-9_-]+', rest)
            unknown = [f for f in used if f not in script_flags[sc]]
            if unknown:
                errors.append(
                    f"{md_path.relative_to(repo_root)}:{lineno}: invalid CLI flag(s) {unknown} for {sc} "
                    f"(valid: {sorted(script_flags[sc])})"
                )
    return errors


def count_repo_unit_tests(repo_root: Path) -> int:
    """Count all unittest test_* methods across tests/test_*.py."""
    tests_dir = repo_root / "tests"
    if not tests_dir.is_dir():
        return 0
    total = 0
    for p in sorted(tests_dir.glob("test_*.py")):
        names, _ = parse_ast_symbols(p)
        total += len([n for n in names if n.startswith("test_")])
    return total


def count_patch_files(repo_root: Path) -> int:
    """Count total patched files across patches/v0.17.0-elden/series."""
    pdir = repo_root / "patches/v0.17.0-elden"
    series_file = pdir / "series"
    if not series_file.is_file():
        return 0
    total = 0
    for line in series_file.read_text(encoding="utf-8").splitlines():
        name = line.strip()
        if not name or name.startswith("#"):
            continue
        pf = pdir / name
        if pf.is_file():
            total += sum(1 for l in pf.read_text(errors="replace").splitlines() if l.startswith("diff --git "))
    return total


def check_cross_doc_consistency(
    repo_root: Path,
    *,
    latest_kg: str,
    pitfall_count: int,
    patch_file_count: int,
) -> list[str]:
    """Mechanically verify cross-doc SHA, pitfall/patch counts, and CLI syntax parity (Pitfall #57)."""
    errors: list[str] = []

    def _read(rel: str) -> str | None:
        p = repo_root / rel
        if not p.is_file():
            errors.append(f"CROSS-DOC DRIFT: missing required doc '{rel}'")
            return None
        return p.read_text(errors="replace")

    def _check_num(rel: str, txt: str, pattern: str, expected: int, label: str) -> None:
        m = re.search(pattern, txt)
        if not m:
            errors.append(f"CROSS-DOC DRIFT in {rel}: missing {label} marker (expected {expected})")
        elif int(m.group(1)) != expected:
            errors.append(f"CROSS-DOC DRIFT in {rel}: {label} is {m.group(1)}, expected {expected}")

    def _check_opt_num(rel: str, txt: str, pattern: str, expected: int, label: str) -> None:
        m = re.search(pattern, txt)
        if m and int(m.group(1)) != expected:
            errors.append(f"CROSS-DOC DRIFT in {rel}: {label} is {m.group(1)}, expected {expected}")

    # README.md (player-facing: enforce latest KNOWN_GOOD SHA; only check pitfall/patch counts if present)
    rz = _read("README.md")
    if rz is not None:
        if latest_kg:
            if latest_kg not in rz:
                errors.append(f"CROSS-DOC DRIFT in README.md: missing latest KNOWN_GOOD '{latest_kg}'")
            m_rz_ai = re.search(r"v\d+\.\d+\.\d+(?:-elden)?\s*/\s*([0-9a-f]{8})", rz)
            if m_rz_ai and m_rz_ai.group(1) != latest_kg:
                errors.append(
                    f"CROSS-DOC DRIFT in README.md: AI-agent prompt KNOWN_GOOD '{m_rz_ai.group(1)}' != '{latest_kg}'"
                )
        _check_opt_num("README.md", rz, r"(\d+)\s*文件分包", patch_file_count, "patch file count")
        _check_opt_num("README.md", rz, r"(\d+)\s*条实机踩坑", pitfall_count, "pitfall count")

    # README.en.md (player-facing: enforce latest KNOWN_GOOD SHA; only check pitfall/patch counts if present)
    re_txt = _read("README.en.md")
    if re_txt is not None:
        if latest_kg:
            if latest_kg not in re_txt:
                errors.append(f"CROSS-DOC DRIFT in README.en.md: missing latest KNOWN_GOOD '{latest_kg}'")
            m_re_ai = re.search(r"v\d+\.\d+\.\d+(?:-elden)?\s*/\s*([0-9a-f]{8})", re_txt)
            if m_re_ai and m_re_ai.group(1) != latest_kg:
                errors.append(
                    f"CROSS-DOC DRIFT in README.en.md: AI-agent prompt KNOWN_GOOD '{m_re_ai.group(1)}' != '{latest_kg}'"
                )
        _check_opt_num("README.en.md", re_txt, r"(\d+)-file patch series", patch_file_count, "patch file count")
        _check_opt_num("README.en.md", re_txt, r"all\s+(\d+)\s+automated hardware-pitfall guards", pitfall_count, "pitfall count")

    # docs/DEVELOPERS.md
    dm = _read("docs/DEVELOPERS.md")
    if dm is not None:
        if latest_kg and latest_kg not in dm:
            errors.append(f"CROSS-DOC DRIFT in docs/DEVELOPERS.md: missing latest KNOWN_GOOD '{latest_kg}'")
        _check_num("docs/DEVELOPERS.md", dm, r"\ball\s+(\d+)\s+real-hardware pitfalls\b", pitfall_count, "pitfall count")
        _check_num("docs/DEVELOPERS.md", dm, r"8 patches,\s*(\d+)\s+files", patch_file_count, "patch file count")

    # docs/DEVELOPERS.zh.md
    dz = _read("docs/DEVELOPERS.zh.md")
    if dz is not None:
        if latest_kg and latest_kg not in dz:
            errors.append(f"CROSS-DOC DRIFT in docs/DEVELOPERS.zh.md: missing latest KNOWN_GOOD '{latest_kg}'")
        _check_num("docs/DEVELOPERS.zh.md", dz, r"全部\s*(\d+)\s*条实机踩坑", pitfall_count, "pitfall count")
        _check_num("docs/DEVELOPERS.zh.md", dz, r"8 份补丁、(\d+)\s*个文件", patch_file_count, "patch file count")

    # docs/PERFORMANCE_OPTIMIZATION_SPEC.md
    ps = _read("docs/PERFORMANCE_OPTIMIZATION_SPEC.md")
    if ps is not None:
        m_hdr = re.search(r"Current Promoted `KNOWN_GOOD`(?:\s*\(`#\d+`\))?(?:\*\*)?:\s*`([0-9a-f]{8})`", ps)
        if not m_hdr:
            errors.append("CROSS-DOC DRIFT in docs/PERFORMANCE_OPTIMIZATION_SPEC.md: missing Current Promoted KNOWN_GOOD header")
        elif latest_kg and m_hdr.group(1) != latest_kg:
            errors.append(f"CROSS-DOC DRIFT in docs/PERFORMANCE_OPTIMIZATION_SPEC.md: header sha8 '{m_hdr.group(1)}' != '{latest_kg}'")
        _check_num("docs/PERFORMANCE_OPTIMIZATION_SPEC.md", ps, r"`(\d+)`-file patch series", patch_file_count, "patch file count")
        _check_num("docs/PERFORMANCE_OPTIMIZATION_SPEC.md", ps, r"`(\d+)` files 100% byte-identical", patch_file_count, "Section 4 patch file count")
        _check_num("docs/PERFORMANCE_OPTIMIZATION_SPEC.md", ps, r"Pitfalls\s+`#1[–-]#?(\d+)`", pitfall_count, "pitfall count")
        m_sec4 = re.search(r"Empirical Verification Ledger \((?:`#\d+`[–-]`#\d+`,\s*)?Live\s+`([0-9a-f]{8})`\)", ps)
        if not m_sec4:
            errors.append("CROSS-DOC DRIFT in docs/PERFORMANCE_OPTIMIZATION_SPEC.md: missing Section 4 ledger header")
        elif latest_kg and m_sec4.group(1) != latest_kg:
            errors.append(f"CROSS-DOC DRIFT in docs/PERFORMANCE_OPTIMIZATION_SPEC.md: Section 4 sha8 '{m_sec4.group(1)}' != '{latest_kg}'")

    # docs/CAMERA_GC08A8_SPEC.md
    cs = _read("docs/CAMERA_GC08A8_SPEC.md")
    if cs is not None:
        m_ckg = re.search(r"current\s+`KNOWN_GOOD`\s+`([0-9a-f]{8})`", cs)
        if not m_ckg:
            errors.append("CROSS-DOC DRIFT in docs/CAMERA_GC08A8_SPEC.md: missing current KNOWN_GOOD sha8")
        elif latest_kg and m_ckg.group(1) != latest_kg:
            errors.append(f"CROSS-DOC DRIFT in docs/CAMERA_GC08A8_SPEC.md: current KNOWN_GOOD '{m_ckg.group(1)}' != '{latest_kg}'")

    # NOTICE
    nt = _read("NOTICE")
    if nt is not None:
        _check_num("NOTICE", nt, r"8 patches,\s*(\d+)\s+files", patch_file_count, "patch file count")

    # CONTRIBUTING.md
    ct = _read("CONTRIBUTING.md")
    if ct is not None:
        m_ct = re.search(r"Verified `KNOWN_GOOD` baseline \(`([0-9a-f]{8})`", ct)
        if not m_ct:
            errors.append("CROSS-DOC DRIFT in CONTRIBUTING.md: missing Verified KNOWN_GOOD baseline sha8")
        elif latest_kg and m_ct.group(1) != latest_kg:
            errors.append(f"CROSS-DOC DRIFT in CONTRIBUTING.md: baseline '{m_ct.group(1)}' != '{latest_kg}'")
        _check_num("CONTRIBUTING.md", ct, r"`(\d+)`-file patch series", patch_file_count, "patch file count")

    # scripts/package_toolkit_release.sh (baseline sync + plain-language user release notes guard)
    pk = _read("scripts/package_toolkit_release.sh")
    if pk is not None:
        if latest_kg:
            for pat, desc in (
                (r"(?:实机验收基线|实机验证版本编号[：:]\s*\*\*|\*\*实机验证版本编号\*\*[：:]\s*\*\*)\s*\\`([0-9a-f]{8})\\`", "ZH release notes baseline sha8"),
                (r"(?:verified against hardware baseline|Hardware-verified build\*\*[：:]\s*\*\*)\s*\\`([0-9a-f]{8})\\`", "EN release notes baseline sha8"),
            ):
                m_pk = re.search(pat, pk)
                if not m_pk:
                    errors.append(f"CROSS-DOC DRIFT in scripts/package_toolkit_release.sh: missing {desc}")
                elif m_pk.group(1) != latest_kg:
                    errors.append(
                        f"CROSS-DOC DRIFT in scripts/package_toolkit_release.sh: {desc} '{m_pk.group(1)}' != '{latest_kg}'"
                    )
        m_rn = re.search(r'cat > "\$OUT_DIR/RELEASE_NOTES\.md" <<EOF\n(.*?)\nEOF', pk, re.S)
        if m_rn:
            rn_body = m_rn.group(1)
            jargon_rules = (
                (r"\b[A-Za-z0-9_/-]+\.(?:cpp|hpp|h|py|toml|c|dts|swift)\b", "code filename"),
                (r"\bPitfalls?\s*#\d+\b", "internal Pitfall ID"),
                (r"\b(?:IOFence|IOSurface|surface_unmap|DBRDISK1|QSEED4|syncUsbSleepHold|s2idle|BCM MM1|V9c quarantine|StockFirmware|VideoBringup|DpuFlip|GopCompose|kSm8750[A-Za-z0-9_]*)\b", "low-level code symbol"),
            )
            for jpat, jdesc in jargon_rules:
                jm = re.search(jpat, rn_body)
                if jm:
                    errors.append(
                        f"PLAIN-LANGUAGE RELEASE NOTES VIOLATION in scripts/package_toolkit_release.sh: "
                        f"found {jdesc} '{jm.group(0)}' in RELEASE_NOTES.md (describe user-visible fixes in plain language instead)"
                    )

    # erhai-camera --dump-eeprom CLI syntax parity (#62): must document standalone 'erhai-camera --dump-eeprom rear|front'
    for rel in ("docs/CAMERA_GC08A8_SPEC.md", "docs/DEVELOPERS.md", "docs/DEVELOPERS.zh.md"):
        doc_txt = _read(rel)
        if doc_txt is None:
            continue
        if re.search(r"\[--dump-eeprom\b", doc_txt):
            errors.append(
                f"CLI SYNTAX DRIFT in {rel}: '[--dump-eeprom ...]' is invalid; "
                f"must document standalone 'erhai-camera --dump-eeprom rear|front [OUT.bin]' (#62)"
            )
        if "erhai-camera --dump-eeprom rear|front" not in doc_txt:
            errors.append(
                f"CLI SYNTAX DRIFT in {rel}: missing standalone 'erhai-camera --dump-eeprom rear|front' syntax (#62)"
            )

    return errors


def check_doc_bloat_caps(repo_root: Path) -> list[str]:
    """Enforce anti-bloat byte budgets on user-facing READMEs and developer docs."""
    errors: list[str] = []
    size_caps = (
        ("README.md", MAX_README_ZH_BYTES),
        ("README.en.md", MAX_README_EN_BYTES),
        ("docs/DEVELOPERS.md", MAX_DEVELOPERS_MD_BYTES),
        ("docs/DEVELOPERS.zh.md", MAX_DEVELOPERS_MD_BYTES),
    )
    for rel, cap in size_caps:
        p = repo_root / rel
        if not p.is_file():
            errors.append(f"Missing required doc: {rel}")
            continue
        sz = p.stat().st_size
        if sz > cap:
            errors.append(f"BLOAT CAP: {rel} is {sz:,} B (cap {cap:,} B); move technical prose to structured configs/tests")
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

    # 1. Structured experiment ledger (config/experiments.jsonl)
    exp_num, latest_kg, exp_errs = parse_experiments_jsonl(repo_root / "config/experiments.jsonl")
    errors.extend(exp_errs)

    test_count = count_repo_unit_tests(repo_root)
    patch_file_count = count_patch_files(repo_root)

    # 2. Pitfall registry: contiguous IDs + 100% executable guard resolution
    reg_ids = [int(p["id"]) for p in pitfalls]
    if reg_ids != list(range(1, len(pitfalls) + 1)):
        errors.append(f"pitfall_registry.toml: non-contiguous pitfall IDs ({reg_ids[:3]}..{reg_ids[-3:]})")

    sym_cache: dict[Path, tuple[set[str], set[str]]] = {}
    code_guarded = 0
    for p in pitfalls:
        enf = p.get("enforcement")
        guards = p.get("guards", [])
        if enf not in ("automated_guard", "script_and_live", "operational_manual"):
            errors.append(f"pitfall #{p['id']}: invalid enforcement '{enf}'")
        if enf in ("automated_guard", "script_and_live"):
            if not guards:
                errors.append(f"pitfall #{p['id']}: enforcement='{enf}' requires at least one executable guard ref")
            else:
                code_guarded += 1
        for g in guards:
            err = check_guard_ref(g, repo_root, sym_cache)
            if err:
                errors.append(f"pitfall #{p['id']}: {err}")

    stats.update({
        "experiments": exp_num,
        "latest_known_good": latest_kg,
        "registered_pitfalls": len(pitfalls),
        "code_guarded_pitfalls": code_guarded,
        "public_unit_tests": test_count,
        "patch_files": patch_file_count,
    })

    # 2b. Structured roadmap spec (config/roadmap.toml)
    roadmap_path = repo_root / "config/roadmap.toml"
    if not roadmap_path.is_file():
        errors.append(f"Missing structured roadmap spec: {roadmap_path}")
        roadmap_ids: set[str] = set()
    else:
        rm = tomllib.loads(roadmap_path.read_text())
        rm_meta = rm.get("meta", {})
        if latest_kg and rm_meta.get("baseline_sha8") != latest_kg:
            errors.append(
                f"config/roadmap.toml baseline_sha8='{rm_meta.get('baseline_sha8')}' != experiments.jsonl '{latest_kg}'"
            )
        if rm_meta.get("baseline_profile") != meta.get("active_profile", ""):
            errors.append(
                f"config/roadmap.toml baseline_profile='{rm_meta.get('baseline_profile')}' != pitfall_registry.toml '{meta.get('active_profile', '')}'"
            )
        tracks = rm.get("tracks", [])
        completed = rm.get("completed", [])
        if not tracks and not completed:
            errors.append("config/roadmap.toml: empty [[tracks]]/[[completed]] lists")
        valid_tiers = {"T1_near", "T2_mid", "T3_long"}
        valid_priorities = {"P0", "P1", "P2", "P3"}
        valid_statuses = {"planned", "in_progress", "blocked", "done", "deferred"}
        valid_risks = {"low", "medium", "high"}
        roadmap_ids = set()
        active_roadmap_ids = set()
        for idx, tr in enumerate(tracks, 1):
            tid = tr.get("id", "")
            if not tid or not re.fullmatch(r"[a-z0-9_]+", str(tid)):
                errors.append(f"config/roadmap.toml track #{idx}: invalid id '{tid}'")
            elif tid in roadmap_ids:
                errors.append(f"config/roadmap.toml: duplicate track id '{tid}'")
            else:
                roadmap_ids.add(tid)
                if tr.get("status") != "done":
                    active_roadmap_ids.add(tid)
            if tr.get("tier") not in valid_tiers:
                errors.append(f"config/roadmap.toml track '{tid}': invalid tier '{tr.get('tier')}'")
            if tr.get("priority") not in valid_priorities:
                errors.append(f"config/roadmap.toml track '{tid}': invalid priority '{tr.get('priority')}'")
            if tr.get("status") not in valid_statuses:
                errors.append(f"config/roadmap.toml track '{tid}': invalid status '{tr.get('status')}'")
            if tr.get("risk") not in valid_risks:
                errors.append(f"config/roadmap.toml track '{tid}': invalid risk '{tr.get('risk')}'")
            for req_field in ("title", "summary", "references", "safety_gates", "acceptance"):
                if not tr.get(req_field):
                    errors.append(f"config/roadmap.toml track '{tid}': missing/empty '{req_field}'")
        for idx, cp in enumerate(completed, 1):
            tid = cp.get("id", "")
            if not tid or not re.fullmatch(r"[a-z0-9_]+", str(tid)):
                errors.append(f"config/roadmap.toml completed #{idx}: invalid id '{tid}'")
            elif tid in roadmap_ids:
                errors.append(f"config/roadmap.toml: duplicate track id '{tid}'")
            else:
                roadmap_ids.add(tid)
            if cp.get("tier") not in valid_tiers:
                errors.append(f"config/roadmap.toml completed '{tid}': invalid tier '{cp.get('tier')}'")
            if cp.get("priority") not in valid_priorities:
                errors.append(f"config/roadmap.toml completed '{tid}': invalid priority '{cp.get('priority')}'")
            for req_field in ("title", "summary"):
                if not cp.get(req_field):
                    errors.append(f"config/roadmap.toml completed '{tid}': missing/empty '{req_field}'")
        stats["roadmap_tracks"] = len(tracks) + len(completed)

    # 3. Single Source of Truth for EldenKeyboard version, active profile & board.toml SIP
    kb_ver = meta.get("keyboard_version", "")
    kb_swift = (repo_root / "tools/EldenKeyboard/EldenFullKeyboard.swift").read_text(errors="replace")
    kb_sh = (repo_root / "tools/EldenKeyboard/build_elden_keyboard.sh").read_text(errors="replace")
    if f'kEldenKeyboardVersion = "{kb_ver}"' not in kb_swift:
        errors.append(f"tools/EldenKeyboard/EldenFullKeyboard.swift missing kEldenKeyboardVersion = \"{kb_ver}\"")
    if f"<string>{kb_ver}</string>" not in kb_sh:
        errors.append(f"tools/EldenKeyboard/build_elden_keyboard.sh Info.plist version != {kb_ver}")

    # 3b. Companion tool build scripts exist
    for rel_build in (
        "tools/EldenOta/build_elden_ota.sh",
        "tools/EldenHaptics/build_elden_haptic.sh",
        "tools/EldenPowerKeySleep/build_elden_powerkey_sleep.sh",
    ):
        if not (repo_root / rel_build).is_file():
            errors.append(f"Missing required companion tool build script: {rel_build}")

    cfg = tomllib.loads((repo_root / "config/elden_config.toml").read_text())
    active_prof = meta.get("active_profile", "")
    if active_prof not in cfg.get("profiles", {}):
        errors.append(f"pitfall_registry.toml active_profile '{active_prof}' not found in config/elden_config.toml")

    board_toml = (repo_root / "boards/elden/board.toml").read_text(errors="replace")
    board_cfg = tomllib.loads(board_toml)
    sip_hex = meta.get("sip_expected_hex", "0x6f")
    if f"lp-sip0 = {sip_hex}" not in board_toml:
        errors.append(f"boards/elden/board.toml missing expected lp-sip0 = {sip_hex}")
    for asmb_key in ("lp-sip1 = 1", "lp-sip2 = 1", "lp-sip3 = 1", "lp-smb1 = 1"):
        if asmb_key not in board_toml:
            errors.append(f"boards/elden/board.toml missing expected [adt.chosen.asmb.u32] {asmb_key} (Pitfall #41)")
    adt_defaults = board_cfg.get("adt", {}).get("defaults", {}).get("u32", {})
    if adt_defaults.get("no-effaceable-storage") != 1:
        errors.append(
            "boards/elden/board.toml missing [adt.defaults.u32] no-effaceable-storage = 1 "
            "(Issue #13 / Pitfall #79: apfs.kext APFSVolumeSetUnlockRecord fails ENXIO and leaves orphaned bound secureaccesstoken.plist)"
        )
    if "# DRAFT board contract" in board_toml or "TODO(stage1)" in board_toml or "TODO(stage2)" in board_toml:
        errors.append("boards/elden/board.toml still contains obsolete Stage 1/2 DRAFT/TODO markers")

    # 3c. v0.15.0 boards/elden/gop.toml exact TB322FC panel geometry invariant (Pitfall #47)
    gop_path = repo_root / "boards/elden/gop.toml"
    if not gop_path.is_file():
        errors.append("Missing required v0.15.0 panel descriptor: boards/elden/gop.toml (Pitfall #47)")
    else:
        gop_cfg = tomllib.loads(gop_path.read_text())
        gop_u32 = gop_cfg.get("arm-io", {}).get("gop-display", {}).get("u32", {})
        gop_u64 = gop_cfg.get("arm-io", {}).get("gop-display", {}).get("u64", {})
        expected_u32 = {
            "native-gop-display": 1,
            "framebuffer-width": 1904,
            "framebuffer-height": 3040,
            "framebuffer-stride": 7616,
            "panel-width-mm": 118,
            "panel-height-mm": 189,
        }
        for k, v in expected_u32.items():
            if gop_u32.get(k) != v:
                errors.append(f"boards/elden/gop.toml u32.{k}={gop_u32.get(k)!r} != {v!r} (Pitfall #47)")
        if gop_u64.get("framebuffer-base") != 0xFC800000 or gop_u64.get("framebuffer-size") != 0x2B00000:
            errors.append("boards/elden/gop.toml u64 framebuffer-base/size mismatch (expected 0xfc800000 / 0x2b00000)")

    # 3d. Board UEFI framebuffer patch (Pitfall #75: overrides OnePlus erhai 3392x2400 -> TB322FC 1904x3040)
    uefi_patch_path = repo_root / "boards/elden/uefi.patch"
    if not uefi_patch_path.is_file():
        errors.append("Missing required board UEFI framebuffer patch: boards/elden/uefi.patch (Pitfall #75)")
    else:
        up_txt = uefi_patch_path.read_text(errors="replace")
        for tok in (
            "+  gSiliciumPkgTokenSpaceGuid.PcdFrameBufferWidth|1904",
            "+  gSiliciumPkgTokenSpaceGuid.PcdFrameBufferHeight|3040",
            "-  gSiliciumPkgTokenSpaceGuid.PcdFrameBufferWidth|3392",
            "-  gSiliciumPkgTokenSpaceGuid.PcdFrameBufferHeight|2400",
        ):
            if tok not in up_txt:
                errors.append(f"boards/elden/uefi.patch missing '{tok}' (Pitfall #75)")

    # 4. Lean user-facing READMEs & DEVELOPERS.md: links, HTML assets, CLI flags, milestone sync, bloat caps
    script_flags = collect_script_cli_flags(repo_root)
    errors.extend(check_doc_bloat_caps(repo_root))
    kb_script = repo_root / "scripts/elden_kb.py"
    if kb_script.is_file():
        import importlib.util as _ilu

        _kb_spec = _ilu.spec_from_file_location("elden_kb_gate", kb_script)
        assert _kb_spec and _kb_spec.loader
        _kb = _ilu.module_from_spec(_kb_spec)
        _kb_spec.loader.exec_module(_kb)
        errors.extend(_kb.check_sync(repo_root))
    for rel in ("README.md", "README.en.md", "docs/DEVELOPERS.md", "docs/DEVELOPERS.zh.md"):
        p = repo_root / rel
        if not p.is_file():
            continue
        errors.extend(check_markdown_links(p, repo_root))
        errors.extend(check_markdown_cli_flags(p, repo_root, script_flags))
        txt = p.read_text(errors="replace")
        for phrase in STALE_STATUS_PHRASES:
            if phrase in txt:
                errors.append(f"{rel}: stale status marker '{phrase}'")

    for extra_md in ("SECURITY.md", "CONTRIBUTING.md", "docs/PERFORMANCE_OPTIMIZATION_SPEC.md", "docs/PREBUILT_AND_INSTALLER_SPEC.md", "docs/FIRST_INSTALL.md", "docs/TROUBLESHOOTING.md"):
        ep = repo_root / extra_md
        if ep.is_file():
            errors.extend(check_markdown_links(ep, repo_root))
            errors.extend(check_markdown_cli_flags(ep, repo_root, script_flags))
            if extra_md == "docs/PERFORMANCE_OPTIMIZATION_SPEC.md":
                ep_txt = ep.read_text(errors="replace")
                for stale_perf in ("pending physical s2idle check", "Pending user physical power-key"):
                    if stale_perf in ep_txt:
                        errors.append(f"{extra_md}: stale status marker '{stale_perf}'")

    for label in ("README.md", "README.en.md"):
        txt = (repo_root / label).read_text(errors="replace")
        if active_prof not in txt:
            errors.append(f"{label}: missing active profile '{active_prof}'")
        if f"--profile {active_prof}" not in txt:
            errors.append(f"{label}: Quick Start CLI commands must reference active profile '--profile {active_prof}'")
        if latest_kg and latest_kg not in txt:
            errors.append(f"{label}: missing latest KNOWN_GOOD '{latest_kg}'")
        if f"v{kb_ver}" not in txt:
            errors.append(f"{label}: missing current EldenKeyboard version 'v{kb_ver}'")
        for old_v in ("v3.1", "v3.2"):
            if old_v in txt:
                errors.append(f"{label}: stale EldenKeyboard version '{old_v}' (expected v{kb_ver})")

    # 4b. Cross-doc SHA/pitfall/patch/CLI syntax parity (Pitfall #57) and builder script invariants
    errors.extend(
        check_cross_doc_consistency(
            repo_root,
            latest_kg=latest_kg,
            pitfall_count=len(pitfalls),
            patch_file_count=patch_file_count,
        )
    )
    pack_sh = repo_root / "scripts/builder/elden-pack-boot.sh"
    if pack_sh.is_file():
        ptxt = pack_sh.read_text(errors="replace")
        if "ELDEN_HIDPI_PORTRAIT" not in ptxt:
            errors.append("scripts/builder/elden-pack-boot.sh missing ELDEN_HIDPI_PORTRAIT derivation/forwarding")

    # 4c. Static patch license, hardware redline, XNU macro collision, boot-arg allowlist, and launchd BTM guards (Pitfalls #56, #58-#59)
    vr_path = repo_root / "scripts/verify_release.py"
    pi_path = repo_root / "scripts/patch_invariants.py"
    if vr_path.is_file():
        import importlib.util
        _vr_spec = importlib.util.spec_from_file_location("check_verify_release", vr_path)
        assert _vr_spec and _vr_spec.loader
        _vr = importlib.util.module_from_spec(_vr_spec)
        _vr_spec.loader.exec_module(_vr)
        cfg_boot_tokens = list(cfg.get("modules", {}).get("required_boot_args", []))
        for prof in cfg.get("profiles", {}).values():
            cfg_boot_tokens.extend(prof.get("extra_boot_args", []))
        errors.extend(_vr.check_boot_arg_keys(cfg_boot_tokens))

        for baseline in ("v0.17.0-elden", "v1.0.0-elden", "v1.1.0-elden"):
            pub_patch_dir_static = repo_root / "patches" / baseline
            if not pub_patch_dir_static.is_dir():
                errors.append(f"Missing patch series: {baseline}")
                continue
            if pi_path.is_file():
                _pi_spec = importlib.util.spec_from_file_location("check_patch_invariants", pi_path)
                assert _pi_spec and _pi_spec.loader
                _pi = importlib.util.module_from_spec(_pi_spec)
                _pi_spec.loader.exec_module(_pi)
            else:
                _pi = _vr
            patch_all = _pi.load_elden_patch_text(pub_patch_dir_static)
            notice_txt = (repo_root / "NOTICE").read_text(errors="replace") if (repo_root / "NOTICE").is_file() else None
            errors.extend(_pi.check_patch_license_and_redlines(patch_all, tools_dir=repo_root / "tools", notice_text=notice_txt))
            errors.extend(_pi.check_xnu_macro_collisions_patch(patch_all))
            errors.extend(_pi.check_elden_charge_limit_patch(patch_all))
            errors.extend(_pi.check_touch_se4_dma_patch(patch_all))
            errors.extend(_pi.check_aw88461_audio_patch(patch_all))
            if baseline == "v0.17.0-elden":
                errors.extend(_pi.check_turnip_metal_texture_usage_patch(patch_all))
            # The v1.0.0 driver lives in TurnipMetal. The host runner checks its pinned source.
            errors.extend(_pi.check_camera_auto_rotate_patch(patch_all))
            errors.extend(_pi.check_build_board_forwarding_patch(patch_all))
            errors.extend(_pi.check_usb_sleep_hold_and_bt_park_patch(patch_all))
            errors.extend(_pi.check_video_pre_pas_powerdown_and_project_mount_patch(patch_all))
            errors.extend(_pi.check_cursor_superseded_retire_and_show_dirty_patch(patch_all))
            errors.extend(_pi.check_usb_power_only_pd_charger_patch(patch_all))
            errors.extend(_pi.check_touch_dynamic_fw_header_patch(patch_all))
            errors.extend(_pi.check_aw86937_haptics_bitfields_patch(patch_all))
            errors.extend(_pi.check_elden_pen_f1_and_sc8541_ibus_patch(patch_all))
            errors.extend(_pi.check_hidpi_ubwc_override_patch(patch_all))
            if baseline != "v0.17.0-elden":
                errors.extend(_pi.check_policy_no_kernel_dw_force_idle_patch(patch_all))
            if baseline == "v1.1.0-elden":
                errors.extend(_pi.check_thermal_warning_no_emergency_sleep_patch(patch_all))
        launchd_roots = [repo_root / "scripts", repo_root / "tools"]
        if workspace_root is not None:
            launchd_roots.append(workspace_root.resolve() / "elden-9008/scripts")
        errors.extend(_vr.check_launchd_inplace_update_safety(launchd_roots))

    # 5. Public repo privacy scan (includes this script itself; zero personal paths/serials/SSIDs/IPs/MACs)
    tok_re = re.compile(r"[A-Za-z0-9._/-]{4,}")
    for fpath in repo_root.rglob("*"):
        if ".git" in fpath.parts or "__pycache__" in fpath.parts or not fpath.is_file():
            continue
        rel_f = fpath.relative_to(repo_root)
        # Skip gitignored local build outputs (.build/ and tools/*/build/)
        if rel_f.parts and (
            rel_f.parts[0] == ".build"
            or (len(rel_f.parts) >= 3 and rel_f.parts[0] == "tools" and rel_f.parts[2] == "build")
        ):
            continue
        if fpath.suffix.lower() in {".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf"}:
            continue
        txt = fpath.read_text(errors="replace")
        for pat, desc in PRIVACY_GENERIC_PATTERNS:
            for m in pat.finditer(txt):
                val = m.group(0)
                if desc == "hardware MAC address" and val.lower() in MAC_ALLOWLIST:
                    continue
                errors.append(f"PRIVACY REDLINE in {rel_f}: found {desc} ('{val}')")
                break
        for tok in set(tok_re.findall(txt)):
            if hashlib.sha256(tok.encode()).hexdigest()[:16] in PRIVACY_TOKEN_SHA256_PREFIXES:
                errors.append(f"PRIVACY REDLINE in {rel_f}: matched redacted personal identifier hash")
                break

    # 6. Optional parent workspace checks (elden_state.toml, lean AGENTS.md, KNOWN_GOOD symlink, dual-repo parity)
    if workspace_root is not None:
        ws_root = workspace_root.resolve()

        state_path = ws_root / "elden_state.toml"
        if not state_path.is_file():
            errors.append(f"Missing structured workspace state: {state_path}")
        else:
            st = tomllib.loads(state_path.read_text())
            ms = st.get("milestone", {})
            if latest_kg and ms.get("known_good_sha8") != latest_kg:
                errors.append(
                    f"elden_state.toml known_good_sha8='{ms.get('known_good_sha8')}' != experiments.jsonl '{latest_kg}'"
                )
            if ms.get("active_profile") != active_prof:
                errors.append(
                    f"elden_state.toml active_profile='{ms.get('active_profile')}' != pitfall_registry.toml '{active_prof}'"
                )
            if roadmap_ids:
                ws_rm_ids = {
                    r.get("id")
                    for r in st.get("roadmap", [])
                    if r.get("tier") != "workspace_only"
                }
                missing_in_ws = sorted(active_roadmap_ids - ws_rm_ids)
                extra_in_ws = sorted(ws_rm_ids - roadmap_ids)
                if missing_in_ws:
                    errors.append(f"elden_state.toml missing active roadmap track(s): {missing_in_ws}")
                if extra_in_ws:
                    errors.append(f"elden_state.toml has unknown roadmap track(s) not in config/roadmap.toml: {extra_in_ws}")

        agents_path = ws_root / "AGENTS.md"
        if agents_path.is_file() and agents_path.stat().st_size > MAX_AGENTS_MD_BYTES:
            errors.append(
                f"BLOAT CAP: AGENTS.md is {agents_path.stat().st_size:,} B (cap {MAX_AGENTS_MD_BYTES:,} B)"
            )

        kg_link = ws_root / "elden-9008/stage2b/releases/KNOWN_GOOD.BOOT.BIN"
        if kg_link.is_file():
            target_name = kg_link.resolve().parent.name
            if latest_kg and latest_kg not in target_name:
                errors.append(f"KNOWN_GOOD.BOOT.BIN symlink ({target_name}) != experiments.jsonl latest KNOWN_GOOD ({latest_kg})")

        # Dual-repo patch & tool parity (subsystem patch series vs monolithic z2 snapshot)
        import importlib.util
        _sp_path = repo_root / "scripts/split_elden_patch.py"
        _sp_spec = importlib.util.spec_from_file_location("split_elden_patch", _sp_path)
        assert _sp_spec and _sp_spec.loader
        _sp = importlib.util.module_from_spec(_sp_spec)
        _sp_spec.loader.exec_module(_sp)
        for ver in ("v1.0.0", "v1.1.0"):
            ws_patch = ws_root / f"elden-9008/patches/z2_elden_{ver}.patch"
            pub_patch_dir = repo_root / f"patches/{ver}-elden"
            if ws_patch.is_file() and pub_patch_dir.is_dir():
                try:
                    _sp.check_parity(ws_patch, pub_patch_dir)
                except (AssertionError, ValueError, FileNotFoundError) as exc:
                    errors.append(f"DRIFT: elden-9008/patches/z2_elden_{ver}.patch != public patches/{ver}-elden/: {exc}")
            elif ws_patch.is_file():
                errors.append(f"DRIFT: missing public subsystem patch directory patches/{ver}-elden/")

        shared_files = [
            "scripts/patch_invariants.py", "scripts/verify_release.py", "scripts/elden_identity.py",
            "scripts/elden_gpt_carve.py", "scripts/elden_powerkey_sleep.c",
            "tools/EldenLockSwitch.h", "tools/EldenLockBackdrop.swift", "tools/EldenPluginContract.swift",
            "tools/SystemUpdate.swift", "tools/EldenIcon.swift", "tools/elden_codesign.sh",
            "tools/TinyASR/native.sh", "tools/EldenMetalNPU/runtime/npud.cpp",
            "tools/EldenKeyboard/build_elden_keyboard.sh", "tools/EldenKeyboard/Pinyin.txt",
            "tools/EldenKeyboard/Lexicon-LICENSE.txt", "tools/EldenStatus/build_elden_status.sh",
            "tools/EldenOta/build_elden_ota.sh", "tools/EldenOta/elden-ota.swift",
            "tools/EldenOta/elden-self-update.py",
        ]
        for component in ("EldenStatus", "EldenKeyboard"):
            shared_files.extend(p.relative_to(repo_root).as_posix()
                                for p in sorted((repo_root / "tools" / component).glob("*.swift")))
        pairs = [(f"elden-9008/{rel}", rel) for rel in shared_files]
        pairs.append(("elden-9008/watch_qdl.py", "scripts/watch_qdl.py"))
        for name in ("elden_build.py", "elden-compile-driver.sh", "elden-pack-boot.sh", "patch_collection_guard.py"):
            pairs.append((f"elden-9008/scripts/z2/{name}", f"scripts/builder/{name}"))
        for rel_ws, rel_pub in pairs:
            pw, pp = ws_root / rel_ws, repo_root / rel_pub
            if not pw.is_file() or not pp.is_file():
                errors.append(f"DRIFT: missing pair {rel_ws} <-> {rel_pub}")
            elif not pw.samefile(pp) and pw.read_bytes() != pp.read_bytes():
                errors.append(f"DRIFT: {rel_ws} differs from public {rel_pub}")

    return errors, stats


def main() -> int:
    ap = argparse.ArgumentParser(description="Structured-Spec & Pitfall-to-Guard Consistency Gate")
    ap.add_argument("--repo", type=Path, default=REPO_ROOT, help="Path to public repo root")
    ap.add_argument("--workspace", type=Path, default=None, help="Optional parent workspace root for dual-repo checks")
    args = ap.parse_args()

    errors, stats = run_checks(args.repo.resolve(), args.workspace)
    print(
        f"=== STRUCTURED SPEC & PITFALL GUARD GATE ===\n"
        f"  Experiments: #{stats.get('experiments')} | Latest KNOWN_GOOD: {stats.get('latest_known_good')}\n"
        f"  Pitfalls   : {stats.get('code_guarded_pitfalls')}/{stats.get('registered_pitfalls')} code-guarded | Roadmap tracks: {stats.get('roadmap_tracks', 0)} | Unit tests: {stats.get('public_unit_tests')}"
    )
    if errors:
        for e in errors:
            print(f"  [FAIL] {e}")
        print(f"RESULT: FAIL ❌ ({len(errors)} violation(s))")
        return 1
    print("RESULT: PASS ✅ (all structured specs, code guards, bloat caps, links, and privacy checks verified)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
