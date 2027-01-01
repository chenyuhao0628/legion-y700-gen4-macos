#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Zero-dependency troubleshooting knowledge-base indexer, hybrid search, and log diagnostician.

Aggregates three canonical repo sources into a lightweight, git-tracked structured index
(`docs/troubleshoot_index.json`) and maintains the quick-lookup symptom table at the top of
`docs/TROUBLESHOOTING.md`:
  1. `docs/TROUBLESHOOTING.md` (sectioned by headings/anchors with exact line ranges)
  2. `config/pitfall_registry.toml` (all structured Pitfall records + guards)
  3. `docs/AI_AGENT_PLAYBOOK.md` (decision matrices & AI failure-signature tables)

Usage:
  python3 scripts/elden_kb.py build
  python3 scripts/elden_kb.py --check
  python3 scripts/elden_kb.py search "Apple ID 验证失败 6001" [--top 5] [--json] [--full]
  python3 scripts/elden_kb.py diagnose ~/Desktop/elden-blackbox.txt [--top 6] [--json]
"""
from __future__ import annotations

import argparse
from collections import Counter
import json
import math
from pathlib import Path
import re
import sys
import tomllib

REPO_ROOT = Path(__file__).resolve().parent.parent
TROUBLESHOOT_REL = Path("docs/TROUBLESHOOTING.md")
PLAYBOOK_REL = Path("docs/AI_AGENT_PLAYBOOK.md")
PITFALLS_REL = Path("config/pitfall_registry.toml")
INDEX_REL = Path("docs/troubleshoot_index.json")

AUTO_INDEX_START = "<!-- AUTO-INDEX:START -->"
AUTO_INDEX_END = "<!-- AUTO-INDEX:END -->"

_HEADING_RE = re.compile(r"^(#{2,3})\s+(.+?)\s*$")
_ANCHOR_RE = re.compile(r"\s*\{#([A-Za-z0-9_-]+)\}")
_SEC_NUM_RE = re.compile(r"^(\d+(?:\.\d+)*)(?:\.|\s)\s*(.+)$")
_PITFALL_GROUP_RE = re.compile(
    r"(?:Pitfalls?|#)\s*#?(\d+)(?:\s*(?:/|,|、|and|&)\s*#?(\d+))*",
    re.IGNORECASE,
)
_CODE_SPAN_RE = re.compile(r"`([^`\n]{2,120})`")
_ASCII_TOK_RE = re.compile(r"0x[0-9a-fA-F]+|[A-Za-z0-9_./:-]+")
_CJK_RUN_RE = re.compile(r"[\u4e00-\u9fff]+")
_CAMEL_SPLIT_RE = re.compile(r"[A-Z]+(?=[A-Z][a-z]|\b)|[A-Z]?[a-z]+|[0-9]+")
_LOG_SIGNAL_RE = re.compile(
    r"error|fail|panic|crash|refused|denied|timeout|unavailable|mismatch|missing|"
    r"not found|code\s*=\s*-?\d+|status\s*[:=]\s*-?\d+|err\s*[:=]\s*-?\d+|"
    r"errno|exception|abort|blocked|stall|freeze|deadlock|spss|baa|pseudonym|shngseed|ramoops",
    re.IGNORECASE,
)

# Generic words that appear in code spans across many sections and are poor diagnostic signatures.
_STOP_SIGNATURES = frozenset({
    "macos", "android", "linux", "windows", "true", "false", "yes", "no", "null", "none",
    "sudo", "reboot", "sync", "diskutil", "ioreg", "sysctl", "defaults", "launchctl",
    "elden", "tb322fc", "qdl", "fastboot", "adb", "ssh", "usb", "wifi", "wi-fi", "bt",
    "esp", "gpt", "apfs", "fat32", "nvram", "boot_a", "boot_b", "sda19", "sda17",
    "boot.bin", "boot.prev.bin", "unixnu.efi", "everyone", "aqua", "ok", "pass", "fail",
})

_SUBSECTION_NOISE_TITLES = frozenset({
    "常见报错", "原因与处理", "实测版本与密钥真相", "安全处理路径", "复现时保留现场",
})


def _extract_pitfall_ids(text: str) -> list[int]:
    ids: set[int] = set()
    # Match explicit Pitfall #N lists (e.g. "Pitfall #129 / #149 / #150 / #153", "Pitfall #74 / #118")
    for m in re.finditer(r"Pitfalls?\s*#?\d+(?:\s*(?:/|,|、)\s*#?\d+)*", text, re.IGNORECASE):
        span = m.group(0)
        for num in re.findall(r"\d+", span):
            n = int(num)
            if 1 <= n <= 9999:
                ids.add(n)
    return sorted(ids)


def _is_useful_signature(sig: str) -> bool:
    s = sig.strip()
    if len(s) < 3 or len(s) > 96:
        return False
    low = s.lower()
    if low in _STOP_SIGNATURES:
        return False
    # Skip full shell pipelines / multi-word shell commands
    if s.startswith(("sudo ", "python3 ", "bash ", "git ", "cp ", "mv ", "rm ", "mkdir ")):
        return False
    if " | " in s or " && " in s or "\n" in s:
        return False
    # Keep hex constants, error codes, dotted/underscored identifiers, key=value tokens, or specific error phrases
    if re.search(r"0x[0-9a-fA-F]{3,}|[A-Za-z][A-Za-z0-9]*[._:-][A-Za-z0-9_.:=-]+|[A-Z]{2,}[0-9]+", s):
        return True
    if any(k in low for k in ("error", "fail", "refused", "unavailable", "not found", "mismatch", "timeout", "denied", "panic", "crash", "code=")):
        return True
    return False


def _extract_signatures(title: str, body: str, max_items: int = 18) -> list[str]:
    found: list[str] = []
    seen: set[str] = set()
    for chunk in (title, body):
        for m in _CODE_SPAN_RE.finditer(chunk):
            cand = m.group(1).strip()
            if not _is_useful_signature(cand):
                continue
            key = cand.lower()
            if key not in seen:
                seen.add(key)
                found.append(cand)
                if len(found) >= max_items:
                    return found
    return found


def _plain_excerpt(body: str, max_chars: int = 220) -> str:
    cleaned_lines: list[str] = []
    in_fence = False
    for raw in body.splitlines():
        s = raw.strip()
        if s.startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence or not s or s.startswith("|") or s.startswith("---"):
            continue
        s = re.sub(r"^[-*>\d.]+\s*", "", s)
        s = re.sub(r"\*\*([^*]+)\*\*", r"\1", s)
        s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", s)
        cleaned_lines.append(s)
        if sum(len(x) for x in cleaned_lines) >= max_chars:
            break
    joined = re.sub(r"\s+", " ", " ".join(cleaned_lines)).strip()
    if len(joined) > max_chars:
        return joined[: max_chars - 1].rstrip() + "…"
    return joined


def _slugify(section: str, title: str, existing: set[str]) -> str:
    base = re.sub(r"[^a-z0-9]+", "-", (section + "-" + title).lower()).strip("-")
    if not base:
        base = "sec"
    slug = base[:48]
    idx = 2
    while slug in existing:
        slug = f"{base[:44]}-{idx}"
        idx += 1
    existing.add(slug)
    return slug


def parse_markdown_sections(path: Path, repo_root: Path, source: str) -> list[dict]:
    """Split a Markdown document into heading-scoped entries with exact 1-based line numbers."""
    lines = path.read_text(encoding="utf-8").splitlines()
    rel = path.relative_to(repo_root).as_posix()
    in_fence = False
    in_auto_index = False
    headings: list[tuple[int, int, str, str]] = []  # (line_1based, level, raw_title, anchor)
    used_anchors: set[str] = set()

    for idx, line in enumerate(lines, 1):
        stripped = line.strip()
        if stripped == AUTO_INDEX_START:
            in_auto_index = True
            continue
        if stripped == AUTO_INDEX_END:
            in_auto_index = False
            continue
        if in_auto_index:
            continue
        if stripped.startswith("```"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        m = _HEADING_RE.match(line)
        if not m:
            continue
        level = len(m.group(1))
        raw_title = m.group(2)
        anchors = _ANCHOR_RE.findall(raw_title)
        clean_title = _ANCHOR_RE.sub("", raw_title).strip()
        anchor = anchors[0] if anchors else ""
        if anchor:
            used_anchors.add(anchor)
        headings.append((idx, level, clean_title, anchor))

    entries: list[dict] = []
    for i, (start_line, level, clean_title, anchor) in enumerate(headings):
        # Compute end_line: stop before next heading of same or higher level (for ## stop at next ## or ###?
        # Keep each heading's direct body + if a ## has no ### children it owns until next ##;
        # if a ## has ### children we include its own lead-in so every line is covered without duplicating ###).
        next_line = headings[i + 1][0] - 1 if i + 1 < len(headings) else len(lines)
        while next_line > start_line and not lines[next_line - 1].strip():
            next_line -= 1
        body = "\n".join(lines[start_line : next_line])

        sec_num = ""
        display_title = clean_title
        sm = _SEC_NUM_RE.match(clean_title)
        if sm:
            sec_num = sm.group(1)
            display_title = sm.group(2).strip()

        if clean_title in _SUBSECTION_NOISE_TITLES and level == 3 and entries:
            # Merge generic sub-headings like "常见报错" / "原因与处理" into their parent ## entry
            parent = entries[-1]
            parent["end_line"] = next_line
            parent_body = "\n".join(lines[parent["start_line"] : next_line])
            parent["pitfalls"] = _extract_pitfall_ids(parent["title"] + "\n" + parent_body)
            parent["signatures"] = _extract_signatures(parent["title"], parent_body)
            parent["excerpt"] = _plain_excerpt(parent_body)
            continue

        resolved_anchor = anchor or _slugify(sec_num or source, display_title, used_anchors)
        entry_id = f"{source}:{resolved_anchor}"
        entries.append({
            "id": entry_id,
            "source": source,
            "path": rel,
            "level": level,
            "section": sec_num,
            "anchor": f"#{anchor}" if anchor else "",
            "start_line": start_line,
            "end_line": max(start_line, next_line),
            "title": clean_title,
            "display_title": display_title,
            "pitfalls": _extract_pitfall_ids(clean_title + "\n" + body),
            "signatures": _extract_signatures(clean_title, body),
            "excerpt": _plain_excerpt(body),
        })
    return entries


def parse_pitfall_registry(path: Path, repo_root: Path, ts_entries: list[dict]) -> list[dict]:
    """Build structured entries from config/pitfall_registry.toml with backlinks to TROUBLESHOOTING sections."""
    reg = tomllib.loads(path.read_text(encoding="utf-8"))
    rel = path.relative_to(repo_root).as_posix()
    raw_lines = path.read_text(encoding="utf-8").splitlines()

    # Map pitfall id -> 1-based line number in pitfall_registry.toml
    id_line: dict[int, int] = {}
    for idx, line in enumerate(raw_lines, 1):
        m = re.match(r"^id\s*=\s*(\d+)\s*$", line.strip())
        if m:
            id_line[int(m.group(1))] = idx

    # Map pitfall id -> TROUBLESHOOTING.md anchors referencing it
    pitfall_to_ts: dict[int, list[str]] = {}
    for e in ts_entries:
        ref = e["anchor"] or (f"§{e['section']}" if e["section"] else e["id"])
        for pid in e["pitfalls"]:
            pitfall_to_ts.setdefault(pid, [])
            if ref not in pitfall_to_ts[pid]:
                pitfall_to_ts[pid].append(ref)

    entries: list[dict] = []
    pitfalls = reg.get("pitfalls", [])
    for idx, item in enumerate(pitfalls):
        pid = int(item["id"])
        subsystem = str(item.get("subsystem", "")).strip()
        severity = str(item.get("severity", "")).strip()
        summary = str(item.get("summary", "")).strip()
        guards = [str(g) for g in item.get("guards", [])]
        start_line = id_line.get(pid, 1)
        next_pid = int(pitfalls[idx + 1]["id"]) if idx + 1 < len(pitfalls) else None
        end_line = (id_line[next_pid] - 2) if (next_pid is not None and next_pid in id_line) else len(raw_lines)

        sigs = _extract_signatures(subsystem, summary, max_items=12)
        for g in guards:
            if "::token:" in g:
                tok = g.split("::token:", 1)[1].strip()
                if _is_useful_signature(tok) and tok.lower() not in {s.lower() for s in sigs}:
                    sigs.append(tok)
        if subsystem and subsystem.lower() not in {s.lower() for s in sigs}:
            sigs.insert(0, subsystem)

        entries.append({
            "id": f"pitfall:{pid}",
            "source": "pitfalls",
            "path": rel,
            "level": 2,
            "section": f"#{pid}",
            "anchor": "",
            "start_line": start_line,
            "end_line": max(start_line, end_line),
            "title": f"Pitfall #{pid} [{severity}] {subsystem}",
            "display_title": subsystem,
            "severity": severity,
            "subsystem": subsystem,
            "pitfalls": [pid],
            "related_troubleshooting": pitfall_to_ts.get(pid, []),
            "signatures": sigs[:16],
            "excerpt": _plain_excerpt(summary, max_chars=240),
        })
    return entries


def build_index_data(repo_root: Path = REPO_ROOT) -> dict:
    """Build the complete structured index dictionary from canonical repo sources."""
    ts_path = repo_root / TROUBLESHOOT_REL
    pb_path = repo_root / PLAYBOOK_REL
    pf_path = repo_root / PITFALLS_REL

    ts_entries = parse_markdown_sections(ts_path, repo_root, "troubleshooting") if ts_path.is_file() else []
    pb_entries = parse_markdown_sections(pb_path, repo_root, "playbook") if pb_path.is_file() else []
    pf_entries = parse_pitfall_registry(pf_path, repo_root, ts_entries) if pf_path.is_file() else []

    all_entries = ts_entries + pf_entries + pb_entries
    return {
        "schema_version": 1,
        "generator": "scripts/elden_kb.py",
        "counts": {
            "total": len(all_entries),
            "troubleshooting": len(ts_entries),
            "pitfalls": len(pf_entries),
            "playbook": len(pb_entries),
        },
        "entries": all_entries,
    }


def render_troubleshooting_toc(index_data: dict) -> str:
    """Render the compact auto-synced symptom lookup table placed at the top of docs/TROUBLESHOOTING.md."""
    ts_entries = [e for e in index_data["entries"] if e["source"] == "troubleshooting"]
    pf_count = index_data["counts"]["pitfalls"]
    lines = [
        AUTO_INDEX_START,
        "## 快速排障索引（症状 / 报错签名速查）",
        "",
        f"> **命令行检索**覆盖本文、全部 {pf_count} 条 Pitfall 与 `AI_AGENT_PLAYBOOK.md`，无需安装额外依赖。<br>",
        "> `python3 scripts/elden_kb.py search \"<报错码或症状>\" --json` · `python3 scripts/elden_kb.py diagnose <黑匣子日志.txt>`",
        "",
        "| 章节 | 症状 / 排障主题 | 关联 Pitfall | 跳转 |",
        "| --- | --- | --- | --- |",
    ]
    for e in ts_entries:
        # Include numbered top-level (## 0..13) and numbered subsections (### 6.1, 7.1..7.10)
        if not e["section"]:
            continue
        sec_label = f"§{e['section']}"
        title = e["display_title"].replace("|", "\\|")
        if len(title) > 76:
            title = title[:75].rstrip()
            if title.count("`") % 2 == 1:
                title += "`"
            title += "…"
        pfs = ", ".join(f"`#{p}`" for p in e["pitfalls"][:6])
        if len(e["pitfalls"]) > 6:
            pfs += " …"
        if not pfs:
            pfs = "—"
        if e["anchor"]:
            jump = f"[直达]({e['anchor']})"
        else:
            jump = f"L{e['start_line']}"
        lines.append(f"| {sec_label} | {title} | {pfs} | {jump} |")
    lines.append(AUTO_INDEX_END)
    return "\n".join(lines)


def apply_troubleshooting_toc(original_text: str, toc_block: str) -> str:
    """Insert or replace the AUTO-INDEX block at the top of docs/TROUBLESHOOTING.md."""
    if AUTO_INDEX_START in original_text and AUTO_INDEX_END in original_text:
        pattern = re.compile(
            re.escape(AUTO_INDEX_START) + r".*?" + re.escape(AUTO_INDEX_END),
            re.DOTALL,
        )
        return pattern.sub(lambda _: toc_block, original_text, count=1)

    marker = "\n---\n"
    pos = original_text.find(marker)
    if pos != -1:
        head = original_text[:pos].rstrip()
        tail = original_text[pos:]
        return f"{head}\n\n{toc_block}\n{tail}"
    return f"{toc_block}\n\n{original_text}"


def sync_files(repo_root: Path = REPO_ROOT) -> tuple[dict, str, str]:
    """Update docs/TROUBLESHOOTING.md quick index (fixed point for line numbers) and docs/troubleshoot_index.json."""
    ts_path = repo_root / TROUBLESHOOT_REL
    idx_path = repo_root / INDEX_REL

    # Two-pass fixed-point sync so line numbers in troubleshoot_index.json reflect the rendered TOC block.
    for _ in range(2):
        data = build_index_data(repo_root)
        toc = render_troubleshooting_toc(data)
        updated_ts = apply_troubleshooting_toc(ts_path.read_text(encoding="utf-8"), toc)
        if ts_path.read_text(encoding="utf-8") != updated_ts:
            ts_path.write_text(updated_ts, encoding="utf-8")

    final_data = build_index_data(repo_root)
    final_toc = render_troubleshooting_toc(final_data)
    final_ts = apply_troubleshooting_toc(ts_path.read_text(encoding="utf-8"), final_toc)
    if ts_path.read_text(encoding="utf-8") != final_ts:
        ts_path.write_text(final_ts, encoding="utf-8")
        final_data = build_index_data(repo_root)

    serialized = json.dumps(final_data, ensure_ascii=False, indent=2) + "\n"
    idx_path.write_text(serialized, encoding="utf-8")
    return final_data, final_ts, serialized


def check_sync(repo_root: Path = REPO_ROOT) -> list[str]:
    """Verify docs/TROUBLESHOOTING.md quick index and docs/troubleshoot_index.json match canonical sources."""
    errors: list[str] = []
    ts_path = repo_root / TROUBLESHOOT_REL
    idx_path = repo_root / INDEX_REL

    if not ts_path.is_file():
        return [f"Missing {TROUBLESHOOT_REL}"]
    if not idx_path.is_file():
        return [f"Missing {INDEX_REL}; run: python3 scripts/elden_kb.py build"]

    expected_data = build_index_data(repo_root)
    expected_toc = render_troubleshooting_toc(expected_data)
    current_ts = ts_path.read_text(encoding="utf-8")
    expected_ts = apply_troubleshooting_toc(current_ts, expected_toc)
    if current_ts != expected_ts:
        errors.append(
            f"{TROUBLESHOOT_REL} AUTO-INDEX quick table is out of sync; run: python3 scripts/elden_kb.py build"
        )

    expected_json = json.dumps(expected_data, ensure_ascii=False, indent=2) + "\n"
    current_json = idx_path.read_text(encoding="utf-8")
    if current_json != expected_json:
        errors.append(
            f"{INDEX_REL} is out of sync with docs/pitfall_registry.toml; run: python3 scripts/elden_kb.py build"
        )
    return errors


def tokenize(text: str) -> list[str]:
    """Hybrid tokenizer: ASCII identifiers/hex + CamelCase/delimited sub-tokens + CJK 2/3-grams."""
    tokens: list[str] = []
    for m in _ASCII_TOK_RE.finditer(text):
        raw = m.group(0)
        low = raw.lower()
        if len(low) >= 2:
            tokens.append(low)
        # Split on punctuation & CamelCase for high recall
        for part in re.split(r"[._:/-]+", raw):
            if not part:
                continue
            pl = part.lower()
            if len(pl) >= 2 and pl != low:
                tokens.append(pl)
            for sub in _CAMEL_SPLIT_RE.findall(part):
                sl = sub.lower()
                if len(sl) >= 2 and sl != pl and sl != low:
                    tokens.append(sl)
    for m in _CJK_RUN_RE.finditer(text):
        run = m.group(0)
        n = len(run)
        if n == 1:
            tokens.append(run)
        else:
            for i in range(n - 1):
                tokens.append(run[i : i + 2])
            for i in range(n - 2):
                tokens.append(run[i : i + 3])
    return tokens


def _load_body(repo_root: Path, entry: dict) -> str:
    p = repo_root / entry["path"]
    if not p.is_file():
        return entry.get("excerpt", "")
    lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
    lo = max(0, int(entry["start_line"]) - 1)
    hi = min(len(lines), int(entry["end_line"]))
    return "\n".join(lines[lo:hi])


def _bm25_scores(docs_tokens: list[list[str]], query_tokens: list[str], k1: float = 1.5, b: float = 0.75) -> list[float]:
    n_docs = len(docs_tokens)
    if n_docs == 0 or not query_tokens:
        return [0.0] * n_docs
    q_unique = list(dict.fromkeys(query_tokens))
    df: Counter[str] = Counter()
    doc_tfs: list[Counter[str]] = []
    total_len = 0
    for toks in docs_tokens:
        tf = Counter(toks)
        doc_tfs.append(tf)
        total_len += len(toks)
        for t in tf:
            if t in q_unique:
                df[t] += 1
    avgdl = max(1.0, total_len / n_docs)

    scores: list[float] = []
    for tf, toks in zip(doc_tfs, docs_tokens):
        dl = len(toks)
        score = 0.0
        for q in q_unique:
            f = tf.get(q, 0)
            if f == 0:
                continue
            idf = math.log(1.0 + (n_docs - df[q] + 0.5) / (df[q] + 0.5))
            score += idf * (f * (k1 + 1.0)) / (f + k1 * (1.0 - b + b * dl / avgdl))
        scores.append(score)
    return scores


def search_kb(
    query: str,
    *,
    repo_root: Path = REPO_ROOT,
    index_data: dict | None = None,
    top: int = 5,
    source: str = "all",
    include_body: bool = False,
) -> list[dict]:
    """Search troubleshooting sections, pitfalls, and playbook with exact-signature boost + hybrid BM25."""
    if index_data is None:
        idx_path = repo_root / INDEX_REL
        if idx_path.is_file():
            index_data = json.loads(idx_path.read_text(encoding="utf-8"))
        else:
            index_data = build_index_data(repo_root)

    entries = [e for e in index_data["entries"] if source == "all" or e["source"] == source]
    if not entries or not query.strip():
        return []

    bodies = [_load_body(repo_root, e) for e in entries]
    q_tokens = tokenize(query)

    title_scores = _bm25_scores([tokenize(e["title"]) for e in entries], q_tokens)
    sig_scores = _bm25_scores([tokenize(" ".join(e.get("signatures", []))) for e in entries], q_tokens)
    body_scores = _bm25_scores([tokenize(b) for b in bodies], q_tokens)

    # Extract explicit Pitfall numbers requested by query (e.g. "158", "#158", "Pitfall #158")
    q_pitfalls: set[int] = set()
    for m in re.finditer(r"(?:pitfall\s*#?|#)(\d{1,4})\b", query, re.IGNORECASE):
        q_pitfalls.add(int(m.group(1)))
    if re.fullmatch(r"\s*\d{1,4}\s*", query):
        q_pitfalls.add(int(query.strip()))

    # High-signal exact terms in query (hex, error codes, technical tokens >= 4 chars, CJK phrases >= 2 chars)
    q_exact_terms = [
        t.lower()
        for t in re.findall(r"0x[0-9a-fA-F]{3,}|[A-Za-z0-9_.:-]{4,}|[\u4e00-\u9fff]{2,}", query)
        if t.lower() not in _STOP_SIGNATURES
    ]

    ranked: list[tuple[float, dict]] = []
    for e, body, ts, ss, bs in zip(entries, bodies, title_scores, sig_scores, body_scores):
        score = 3.0 * ts + 3.5 * ss + 1.0 * bs
        matched_sigs: list[str] = []

        # Exact Pitfall ID boost
        if q_pitfalls and q_pitfalls.intersection(e.get("pitfalls", [])):
            score += 22.0 if e["source"] == "troubleshooting" else 18.0
            matched_sigs.extend(f"Pitfall #{p}" for p in sorted(q_pitfalls.intersection(e.get("pitfalls", []))))

        body_low = body.lower()
        title_low = e["title"].lower()
        for sig in e.get("signatures", []):
            sig_low = sig.lower()
            if len(sig_low) >= 4 and (sig_low in query.lower() or any(qt == sig_low for qt in q_exact_terms)):
                score += 14.0
                if sig not in matched_sigs:
                    matched_sigs.append(sig)

        for qt in q_exact_terms:
            if qt in title_low:
                score += 5.0
            elif qt in body_low:
                score += 2.5
                if len(matched_sigs) < 6 and qt not in {m.lower() for m in matched_sigs}:
                    matched_sigs.append(qt)

        if score <= 0.0:
            continue

        # Slight preference for actionable TROUBLESHOOTING sections when tied with raw pitfall summary
        if e["source"] == "troubleshooting":
            score *= 1.08

        rec = {
            "score": round(score, 2),
            "id": e["id"],
            "source": e["source"],
            "path": e["path"],
            "lines": f"{e['start_line']}-{e['end_line']}",
            "section": e.get("section", ""),
            "anchor": e.get("anchor", ""),
            "title": e["title"],
            "pitfalls": e.get("pitfalls", []),
            "matched_signatures": matched_sigs[:8],
            "excerpt": e.get("excerpt", ""),
        }
        if e.get("related_troubleshooting"):
            rec["related_troubleshooting"] = e["related_troubleshooting"]
        if include_body:
            rec["body"] = body
        ranked.append((score, rec))

    ranked.sort(key=lambda item: (-item[0], item[1]["id"]))
    return [item[1] for item in ranked[:top]]


def diagnose_log(
    log_text: str,
    *,
    repo_root: Path = REPO_ROOT,
    index_data: dict | None = None,
    top: int = 6,
) -> dict:
    """Diagnose raw blackbox/serial/system logs by scanning known signatures + error lines."""
    if index_data is None:
        idx_path = repo_root / INDEX_REL
        if idx_path.is_file():
            index_data = json.loads(idx_path.read_text(encoding="utf-8"))
        else:
            index_data = build_index_data(repo_root)

    log_low = log_text.lower()
    # 1. Direct signature hits across all indexed entries
    sig_hits: list[tuple[float, dict, list[str]]] = []
    for e in index_data["entries"]:
        hits: list[str] = []
        for sig in e.get("signatures", []):
            sl = sig.lower()
            if len(sl) < 6 or sl in _STOP_SIGNATURES:
                continue
            if sl in log_low:
                hits.append(sig)
        if hits:
            bonus = sum(12.0 + min(len(h), 40) * 0.2 for h in hits)
            if e["source"] == "troubleshooting":
                bonus *= 1.15
            sig_hits.append((bonus, e, hits))

    # 2. Extract high-signal error lines for hybrid BM25 fallback/reinforcement
    signal_lines = [
        ln.strip()
        for ln in log_text.splitlines()
        if ln.strip() and _LOG_SIGNAL_RE.search(ln)
    ]
    bm25_query = "\n".join(signal_lines[:60]) if signal_lines else log_text[:4000]
    bm25_results = search_kb(bm25_query, repo_root=repo_root, index_data=index_data, top=max(top * 2, 12))

    merged: dict[str, dict] = {}
    for rec in bm25_results:
        merged[rec["id"]] = dict(rec)
    for bonus, e, hits in sig_hits:
        if e["id"] in merged:
            merged[e["id"]]["score"] = round(merged[e["id"]]["score"] + bonus, 2)
            existing = list(merged[e["id"]].get("matched_signatures", []))
            for h in hits:
                if h not in existing:
                    existing.insert(0, h)
            merged[e["id"]]["matched_signatures"] = existing[:8]
        else:
            merged[e["id"]] = {
                "score": round(bonus, 2),
                "id": e["id"],
                "source": e["source"],
                "path": e["path"],
                "lines": f"{e['start_line']}-{e['end_line']}",
                "section": e.get("section", ""),
                "anchor": e.get("anchor", ""),
                "title": e["title"],
                "pitfalls": e.get("pitfalls", []),
                "matched_signatures": hits[:8],
                "excerpt": e.get("excerpt", ""),
            }
            if e.get("related_troubleshooting"):
                merged[e["id"]]["related_troubleshooting"] = e["related_troubleshooting"]

    results = sorted(merged.values(), key=lambda r: (-r["score"], r["id"]))[:top]
    return {
        "signal_lines_scanned": len(signal_lines),
        "direct_signature_matches": len(sig_hits),
        "matches": results,
    }


def _read_diag_input(target: str) -> str:
    if target == "-":
        return sys.stdin.read()
    p = Path(target)
    if p.is_dir():
        chunks: list[str] = []
        for child in sorted(p.rglob("*.txt")):
            if child.stat().st_size <= 2 * 1024 * 1024:
                chunks.append(f"=== {child.name} ===\n" + child.read_text(encoding="utf-8", errors="replace"))
        if not chunks:
            raise FileNotFoundError(f"No readable .txt logs inside directory: {p}")
        return "\n".join(chunks)
    if not p.is_file():
        raise FileNotFoundError(f"Log file not found: {p}")
    return p.read_text(encoding="utf-8", errors="replace")


def _print_matches(matches: list[dict], *, full: bool = False) -> None:
    if not matches:
        print("No matching troubleshooting entries found.")
        return
    for rank, m in enumerate(matches, 1):
        loc = f"{m['path']}#L{m['lines']}"
        anchor = f" ({m['anchor']})" if m.get("anchor") else ""
        pfs = f" | Pitfalls: {', '.join(f'#{p}' for p in m['pitfalls'])}" if m.get("pitfalls") else ""
        print(f"[{rank}] (score={m['score']}) {m['title']}")
        print(f"    Location : {loc}{anchor}{pfs}")
        if m.get("matched_signatures"):
            print(f"    Matched  : {', '.join(m['matched_signatures'])}")
        if m.get("related_troubleshooting"):
            print(f"    See Docs : {', '.join(m['related_troubleshooting'])}")
        if full and m.get("body"):
            print("    ---")
            for ln in m["body"].splitlines():
                print(f"    {ln}")
        elif m.get("excerpt"):
            print(f"    Excerpt  : {m['excerpt']}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Elden zero-dependency troubleshooting KB indexer & search CLI")
    ap.add_argument("--repo-root", type=Path, default=REPO_ROOT, help=argparse.SUPPRESS)
    ap.add_argument("--check", action="store_true", help="Verify quick index & troubleshoot_index.json are in sync")
    sub = ap.add_subparsers(dest="cmd")

    sub.add_parser("build", help="Rebuild docs/troubleshoot_index.json and docs/TROUBLESHOOTING.md quick index")

    p_search = sub.add_parser("search", help="Hybrid search across TROUBLESHOOTING, pitfalls, and AI playbook")
    p_search.add_argument("query", nargs="+", help="Error code, symbol, Pitfall ID, or Chinese/English symptom")
    p_search.add_argument("--top", type=int, default=5, help="Max results (default: 5)")
    p_search.add_argument("--source", choices=("all", "troubleshooting", "pitfalls", "playbook"), default="all")
    p_search.add_argument("--json", action="store_true", help="Emit machine-readable JSON")
    p_search.add_argument("--full", action="store_true", help="Include full section body text")

    p_diag = sub.add_parser("diagnose", help="Auto-diagnose a blackbox log file, directory, or stdin ('-')")
    p_diag.add_argument("input", help="Path to log file, blackbox directory, or '-' for stdin")
    p_diag.add_argument("--top", type=int, default=6, help="Max candidate root causes (default: 6)")
    p_diag.add_argument("--json", action="store_true", help="Emit machine-readable JSON")

    args = ap.parse_args(argv)
    root = args.repo_root.resolve()

    if args.check:
        errs = check_sync(root)
        if errs:
            for e in errs:
                print(f"[FAIL] {e}", file=sys.stderr)
            return 1
        data = json.loads((root / INDEX_REL).read_text(encoding="utf-8"))
        c = data["counts"]
        print(
            f"PASS: {INDEX_REL} & {TROUBLESHOOT_REL} quick index in sync "
            f"({c['total']} entries: {c['troubleshooting']} troubleshooting, {c['pitfalls']} pitfalls, {c['playbook']} playbook)"
        )
        return 0

    if args.cmd == "build":
        data, _, _ = sync_files(root)
        c = data["counts"]
        print(
            f"Built {INDEX_REL} & updated {TROUBLESHOOT_REL} quick index "
            f"({c['total']} entries: {c['troubleshooting']} troubleshooting, {c['pitfalls']} pitfalls, {c['playbook']} playbook)"
        )
        return 0

    if args.cmd == "search":
        q = " ".join(args.query)
        res = search_kb(q, repo_root=root, top=args.top, source=args.source, include_body=args.full)
        if args.json:
            print(json.dumps({"query": q, "results": res}, ensure_ascii=False, indent=2))
        else:
            _print_matches(res, full=args.full)
        return 0

    if args.cmd == "diagnose":
        raw = _read_diag_input(args.input)
        report = diagnose_log(raw, repo_root=root, top=args.top)
        if args.json:
            print(json.dumps(report, ensure_ascii=False, indent=2))
        else:
            print(
                f"Scanned {report['signal_lines_scanned']} error/signal line(s), "
                f"{report['direct_signature_matches']} direct signature match(es):"
            )
            _print_matches(report["matches"])
        return 0

    ap.print_help()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
