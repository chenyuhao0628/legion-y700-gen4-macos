#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Rank sampled GPU time by actual shader, dispatch geometry and IR3 allocation.

One process per input. Do not extrapolate samples to wall time. The two
timestamp fences perturb execution and this trace excludes non-compute work.
"""
import argparse
import csv
from collections import Counter, defaultdict
from pathlib import Path
import re
import statistics
import sys


def fields(tokens):
    result = {}
    for token in tokens:
        k, v = token.split("=", 1)
        if k in result or not re.fullmatch(r"[a-z0-9_]+", k):
            raise ValueError("duplicate or invalid key")
        if k == "entry":
            if not re.fullmatch(r"[a-zA-Z0-9_]{1,96}", v):
                raise ValueError("invalid entry")
            result[k] = v
        elif k in ("groups", "threads", "mnk"):
            if not re.fullmatch(r"[0-9]+,[0-9]+,[0-9]+", v):
                raise ValueError("invalid triple")
            result[k] = v
        elif v.isascii() and v.isdecimal():
            result[k] = int(v)
        else:
            raise ValueError("invalid counter")
    return result


def summarize(lines):
    config = None
    kernels, stats, buffers = {}, {}, {}
    jobs = Counter()
    times = defaultdict(list)
    for line in lines:
        t = line.split()
        if not t:
            continue
        tag = t[0]
        if tag in {"RING", "SLOT", "BATCH_RUN", "ALLOC", "HVX"}:
            raise ValueError("accelerator activity in GPU control")
        if tag == "GPUPROFILE":
            if config is not None:
                raise ValueError("use a separate trace for each process")
            config = fields(t[1:])
        elif tag in {"GPUCB", "GPUKERNEL", "IR3"}:
            table = {"GPUCB": buffers, "GPUKERNEL": kernels, "IR3": stats}[tag]
            key = int(t[1])
            if key in table or key <= 0:
                raise ValueError("duplicate or invalid record")
            table[key] = fields(t[2:])
        elif tag == "GPUJOB":
            rec, idx = map(int, t[1:3])
            d = fields(t[3:])
            if not d["ns"]:
                raise ValueError("missing GPU timestamp")
            jobs[rec] += 1
            times[idx, d["groups"], d["threads"], d["tg"], d["mnk"]].append(d["ns"])
    if not config or config["apple7"] not in (0, 1) or config["rate"] > 65536:
        raise ValueError("missing or invalid diagnostic header")
    if set(jobs) - buffers.keys():
        raise ValueError("truncated GPU recording")
    counts = Counter()
    for key, b in buffers.items():
        if b["ok"] != 1 or jobs[key] != b["sampled"] or b["sampled"] + b["skipped"] > b["seen"]:
            raise ValueError("failed or incomplete recording")
        if config["rate"] == 1 and b["sampled"] + b["skipped"] != b["seen"]:
            raise ValueError("missing full-rate records")
        for k in ("sampled", "skipped", "seen", "redirected"):
            counts[k] += b[k]
    if bool(config["rate"]) != bool(times):
        raise ValueError("unexpected or missing timed samples")
    rows = []
    total = sum(map(sum, times.values()))
    for (i, groups, threads, tg, mnk), data in times.items():
        if i not in kernels or i not in stats or stats[i].get("ok") not in (0, 1):
            raise ValueError("missing shader metadata")
        ir = stats[i]
        if ir["ok"] and not {"regs", "half", "wave", "waves", "ldp", "stp", "inst", "nop"} <= ir.keys():
            raise ValueError("incomplete IR3 statistics")
        rows.append(dict(pipeline=i, entry=kernels[i]["entry"], groups=groups, threads=threads,
                         tg=tg, mnk=mnk, logical=kernels[i]["logical"], calls=len(data),
                         sample_ms=sum(data)/1e6, median_us=statistics.median(data)/1000,
                         sample_pct=round(100*sum(data)/total, 3), **ir))
    return {**config, **counts}, sorted(rows, key=lambda r: -r["sample_ms"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    args = parser.parse_args()
    try:
        with args.log.open(errors="replace") as f:
            summary, rows = summarize(f)
    except (ValueError, IndexError, KeyError) as e:
        parser.error(f"unusable GPU trace ({e})")
    print(summary, file=sys.stderr)
    if rows:
        writer = csv.DictWriter(sys.stdout, fieldnames=list(dict.fromkeys(k for r in rows for k in r)))
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    main()
