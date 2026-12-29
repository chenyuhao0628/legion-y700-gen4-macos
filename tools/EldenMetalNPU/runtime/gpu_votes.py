#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Read GPU FrameTrace v2 DCVS requests into CSV. No inferred external DRAM traffic."""
import argparse
import csv
from pathlib import Path
import struct
import sys

HEADER = struct.Struct("<8IQQ")
ENTRY = struct.Struct("<Q4I")


def requests(data):
    magic, version, entry, capacity, on, numer, denom, _, end, now = HEADER.unpack_from(data)
    if (magic != 0x31525445 or version != 2 or entry != ENTRY.size or not capacity or on
            or not numer or not denom or len(data) != HEADER.size + entry * capacity):
        raise ValueError("expected a stopped ETR1 GPU ring (version 2)")
    rows = []
    for slot in range(max(0, end-capacity), end):
        when, kind, request, status, code = ENTRY.unpack_from(data, HEADER.size + slot % capacity * entry)
        if kind != 8:
            continue
        enabled, refresh, valid = (code >> 9) & 1, (code >> 8) & 1, (request >> 8) & 1
        if when > now or (valid and not enabled) or (refresh and not valid) or (code >> 16) > 1000:
            raise ValueError("inconsistent bandwidth event")
        rows.append((when, (now-when)*numer/denom*1e-6, code & 255, request & 255, code >> 16,
                     enabled, refresh, f"{request:#010x}", f"{status:#010x}", request >> 16 if valid else '',
                     request >> 16 if valid and not status else ''))
    return sorted(rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('trace', type=Path)
    try:
        rows = requests(parser.parse_args().trace.read_bytes())
    except (ValueError, OSError, struct.error) as e:
        parser.error(str(e))
    if not rows:
        parser.error("no kind 8 events, bandwidth support unknown")
    out = csv.writer(sys.stdout)
    out.writerow("timestamp age_ms level bus busy_permille m7 refresh request return_code requested_ab_q16 successful_ab_q16".split())
    out.writerows(rows)
