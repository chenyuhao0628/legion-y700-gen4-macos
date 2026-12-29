#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Reconcile a single driver's FIFO trace, optional kernel samples and GPU fences."""
import argparse
from dataclasses import dataclass
import math
from pathlib import Path
import re


@dataclass(frozen=True)
class Slot:
    seq: int
    index: int
    pack: int
    store: int
    sent: int
    received: int
    latency: int
    wait: int
    sleep: int
    work: int
    invalidate: int
    panel: int
    flush: int
    dsp_start: int
    dsp_end: int
    prepared_at: int

    def enclosed(self, start, end):
        # A complete host interval proves containment, regardless of DSP clock offset.
        return start < self.sent < self.received < end

    def intersects(self, start, end):
        # Sufficient timing test, not an exact timeline. Even after discounting
        # 5% plus 10 us, can all panel work fit outside the GPU interval?
        outside = max(0, start-self.sent) + max(0, self.received-end)
        return self.work * 0.95 > outside + 10


def packet_order(rows, panels, parts):
    """(physical slot, logical column, inner tile, last part in wave)."""
    if parts > 4:
        for column in range(panels):
            for _ in range(rows):
                for k in range(parts):
                    yield k % 4, column, k, k % 4 == 3 or k+1 == parts
    else:
        width = 4 // parts
        for first in range(0, panels, width):
            for _ in range(rows):
                for column in range(first, min(first+width, panels)):
                    for k in range(parts):
                        yield (column-first)*parts+k, column, k, k+1 == parts


@dataclass(frozen=True)
class Bands:
    first: int
    rows: int
    waves: int
    gpu_rows: int
    submits: int
    prefix: int
    convert: int
    service: int
    total: int
    legacy_slots: int = 0

    @classmethod
    def parse(cls, line):
        match = re.fullmatch(
            r'(?:BANDS (\d+) bands=(\d+) slots=(\d+)|STREAM (\d+) bands=(\d+) waves=(\d+)) '
            r'gpu_rows=(\d+) submits=(\d+) prefix_us=(\d+) convert_us=(\d+) service_us=(\d+) total_us=(\d+)', line)
        if not match:
            raise ValueError('malformed row bands')
        if match[1]:
            first, rows, slots = map(int, match.groups()[:3])
            if not (2 <= rows <= 4 and 1 <= slots <= 4):
                raise ValueError('invalid legacy bands')
            return cls(first, rows, rows, *map(int, match.groups()[6:]), legacy_slots=slots)
        return cls(*map(int, match.groups()[3:]))

    def verify(self, batch, slots, phases, order):
        starts = [i for i, (slot, *_) in enumerate(order) if slot == 0]
        if not (self.first == batch.first and self.waves == len(starts) >= 2
                and self.submits == self.waves+2 and batch.rows == 512*self.rows
                and batch.gpu == 64 and self.gpu_rows >= 64 and not self.gpu_rows % 32
                and (not self.legacy_slots or (len(slots) == self.waves*self.legacy_slots
                                               and self.gpu_rows-64+batch.rows <= 2048))
                and abs(batch.end-batch.start-self.prefix) <= 1
                and abs(batch.published-slots[0].prepared_at-self.total) <= 1
                and sum(s.pack+s.store for s in slots) == self.convert
                and sum(s.invalidate+s.panel+s.flush for s in slots) == self.service):
            raise ValueError('inconsistent row bands')
        fence = 0
        for i, end in zip(starts, starts[1:]+[len(order)]):
            wave = slots[i:end]
            stores = [(p[3], p[4]) for p in phases[i:end] if p[3]]
            if (not stores or min(s.prepared_at for s in wave) < fence
                    or min(a for a, _ in stores) < max(batch.end, max(s.received for s in wave))):
                raise ValueError('premature row band reuse')
            fence = max(b for _, b in stores)
        if fence > batch.done:
            raise ValueError('missing row band fence')


@dataclass(frozen=True)
class Batch:
    first: int
    count: int
    rows: int
    cols: int
    depth: int
    gpu: int
    audit: int
    ok: int
    start: int
    end: int
    ready: int
    done: int
    published: int
    sync: int
    idle: int
    rms: float
    peak: float

    def verify(self, policy, slots, phases, mode, bands=None):
        if len(policy) != 10 or policy[:3] != [self.rows, self.cols, self.depth] or policy[-2:] != [self.gpu, self.count]:
            raise ValueError('unmatched scheduler choice')
        parts = (self.depth+1023)//1024
        panels = (self.cols-self.gpu+64+1023)//1024
        rows = bands.rows if bands else 1
        if not (1 <= rows <= 256 and 0 < self.rows <= 512*rows and 0 < self.depth and 0 < self.gpu < self.cols
                and self.gpu % 64 == 0 and len(slots) == len(phases) == self.count == parts*panels*rows
                and 1 <= self.count <= (256 if bands else 4) and self.start < self.end <= self.done <= self.published
                and self.ready <= self.done and self.audit in (0, 1) and self.ok == 1
                and 0 <= self.rms <= 0.001 and 0 <= self.peak < math.inf):
            raise ValueError(f'invalid split, timing or guard at {self.first}')
        order = list(packet_order(rows, panels, parts))
        if bands:
            if mode != 'parallel' or self.depth % 32 or 0 < self.cols % 1024 < 8:
                raise ValueError('invalid stream geometry or mode')
            bands.verify(self, slots, phases, order)
        for j, (s, phase) in enumerate(zip(slots, phases)):
            seq, a, b, c, d = phase
            store = (bands or not self.audit) and order[j][3]
            if not (seq == self.first+j == s.seq and order[j][0] == s.index and a == s.prepared_at
                    and a < b <= s.sent < s.received <= self.published and abs(b-a-s.pack) <= 1
                    and 0 < s.work <= s.panel and s.latency >= s.wait >= s.sleep >= 0
                    and (s.dsp_end-s.dsp_start) % (1 << 32) == s.invalidate+s.panel+s.flush
                    and (s.received <= c < d <= self.published and abs(d-c-s.store) <= 1
                         if store else c == d == s.store == 0)):
                raise ValueError(f'inconsistent slot {s.seq}')
            if mode == 'serial' and s.sent < self.end:
                raise ValueError('overlap in serial control')


def check_tiles(batch, fields, previous):
    """Check extents against the split, including the last short packet."""
    first, keep, *plans = fields
    if first != batch.first or keep not in (0, 16384, 32768) or len(plans) != batch.count:
        raise ValueError('invalid tile header')
    parts = (batch.depth+1023)//1024
    if keep and (parts != 1 or not previous or previous.first+previous.count != first or
                 (previous.rows, previous.depth) != (batch.rows, batch.depth) or
                 (keep == 32768 and (previous.count != 1 or previous.cols != batch.cols or
                                     previous.gpu != batch.gpu))):
        raise ValueError('invalid retention')
    banded = batch.rows > 512 or batch.count > 4
    if banded and keep:
        raise ValueError('invalid band retention')
    width = batch.cols-batch.gpu+64
    order = packet_order(max(1, batch.rows//512), (width+1023)//1024, parts)
    for plan, (i, col, k, _) in zip(plans, order):
        cols = min(1024, width-1024*col)
        depth = min(1024, batch.depth-1024*k)
        geometry = (min(512, batch.rows)-1)//32 | ((cols-1)//32 << 4) | ((depth-1)//32 << 9)
        flags = (keep,) if not i or banded else (0, 16384) if parts == 1 else (0,)
        if plan not in [geometry | flag for flag in flags]:
            raise ValueError('bad tile plan')


def check_planes(lines):
    """Validate all planes and slots, including partial final waves."""
    runs, jobs = [], []
    for line in lines:
        if line.startswith('BJOB '):
            seq, slot, latency, wait, work, inv, panel, flush = map(int, line.split()[1:])
            if not (slot == len(jobs) % 4 and latency >= wait >= 0 and 0 < work <= panel
                    and min(inv, flush) >= 0 and (not jobs or seq == jobs[-1][0]+1)):
                raise ValueError('invalid plane job')
            jobs.append((seq, slot, latency, wait, work, inv, panel, flush))
        if line.startswith('BATCH_RUN '):
            fields = line.split()[1:]
            first, m, n, k, planes, count, audit, ok, gpu, dsp, total = map(int, fields[:-2])
            rms, peak = map(float, fields[-2:])
            if not (jobs and jobs[0][0] == first and len(jobs) == count and
                    2 <= count <= min(16, planes) and 4 <= planes <= 256 and
                    0 < m <= 512 and 0 < n <= 1024 and 0 < k <= 1024 and not k % 32 and
                    ok == 1 and audit in (0, 1) and 0 <= rms <= .001 and 0 <= peak < math.inf and
                    total >= gpu > 0 and dsp == sum(sum(x[5:]) for x in jobs)):
                raise ValueError('invalid plane validation or timings')
            runs.append((first, count, audit, jobs))
            jobs = []
        elif jobs and line.startswith(('LOAD ', 'RING ', 'SLOT ')):
            raise ValueError('missing plane result')
    if jobs or (runs and not runs[0][2]):
        raise ValueError('incomplete plane qualification')
    return runs


def check(lines, mode, *, broker=False):
    if not any(s.startswith('TEST Metal driver: ExperimentAdrenoDevice') for s in lines):
        raise ValueError('no trial driver')
    if any(s.startswith(('QUEUE fallback', 'UNIFIED ', 'DMA refused')) for s in lines):
        raise ValueError('mixed transport or failed queue')
    mapped = [s for s in lines if s.startswith('DMA mapped ')]
    alias = [s.strip() for s in lines if s.startswith('DMA Metal ')]
    batches, slots, phases, policy = [], [], [], []
    bands = None
    planes = check_planes(lines)
    plane_iter = iter(planes)
    next_seq = start = None
    tiled = any(line.startswith(('TILES ', 'STREAM ')) for line in lines)
    tile_count = 0
    for line in lines:
        if line.startswith('BATCH_RUN '):
            first, count, audit, _ = next(plane_iter)
            if (next_seq is not None and first != next_seq) or (mode == 'audit' and not audit):
                raise ValueError('nonconsecutive planes or published audit')
            if start is None:
                start = first
            next_seq = first + count
        if line.startswith('TILES '):
            if tile_count+1 != len(batches):
                raise ValueError('orphan tile plan')
            check_tiles(batches[-1][0], list(map(int, line.split()[1:])),
                        batches[-2][0] if tile_count else None)
            tile_count += 1
        if line.startswith('LOAD '):
            if policy:
                raise ValueError('incomplete batch')
            policy = list(map(int, line.split()[1:]))
        if line.startswith(('BANDS ', 'STREAM ')):
            if bands:
                raise ValueError('duplicate row bands')
            bands = Bands.parse(line)
        if line.startswith('PHASE '):
            phases.append(list(map(int, line.split()[1:])))
        if line.startswith('SLOT '):
            slots.append(Slot(*map(int, line.split()[1:])))
        if line.startswith('RING '):
            fields = line.split()[1:]
            batch = Batch(*map(int, fields[:-2]), *map(float, fields[-2:]))
            batch.verify(policy, slots, phases, mode, bands)
            bands = None
            if next_seq is not None and batch.first != next_seq:
                raise ValueError('nonconsecutive completion')
            if start is None:
                start = batch.first
            next_seq = batch.first + batch.count
            batches.append((batch, slots, phases, policy))
            slots, phases, policy = [], [], []
    if bands or slots or phases or policy or (tiled and tile_count != len(batches)):
        raise ValueError('truncated trace')
    if mode == 'gpu':
        if mapped or alias or batches or planes:
            raise ValueError('queue active on GPU control')
        return []
    if start is None or (batches and not batches[0][0].audit):
        raise ValueError('missing qualification')
    if broker:
        # The daemon's sequence space is shared between clients. Client
        # logs alone never prove the physical mapping or kernel identity.
        if mapped or alias != ['DMA Metal ready=1 pack=1 store=1']:
            raise ValueError('missing broker setup')
    elif mapped != [f'DMA mapped bytes=16777216 prior={start-1}'] or alias != ['DMA Metal alias=1 pack=1 store=1']:
        raise ValueError('missing queue mapping')
    if (mode == 'audit') != (all(b.audit for b, *_ in batches) and all(p[2] for p in planes)):
        raise ValueError('unexpected audit or publication')
    return batches


def match_kernel(lines, batches):
    samples = {}
    index = {s.seq: s for _, slots, *_ in batches for s in slots}
    for line in lines:
        m = re.search(r'queue seq=(\d+) slot=(\d+) batch=(\d+) elapsed_us=(\d+) wait_us=(\d+) polls=(\d+) dsp_us=(\d+)', line)
        if not m:
            continue
        seq, slot, count, elapsed, wait, polls, dsp = map(int, m.groups())
        if seq in index:
            s = index[seq]
            if (s.index, s.latency, s.wait, s.work) != (slot, elapsed, wait, dsp):
                raise ValueError(f'kernel timing mismatch at {seq}')
            samples[seq] = (count, polls)
    return samples


def clock_bounds(batches, margin=15):
    """Bound a constant host minus DSP clock offset for one short process.

    Assumes both clocks advance at the same rate. Intersect the causal
    bounds for each job, then add a margin at both ends. Never compare
    unadjusted counters. Decline to extrapolate across a DSP timer wrap.
    """
    jobs = [z for _, slots, *_ in batches for z in slots]
    if (not jobs or any(z.dsp_end < z.dsp_start for z in jobs)
            or any(cur.dsp_start < prev.dsp_end for prev, cur in zip(jobs, jobs[1:]))):
        return None
    lo = max(z.sent-z.dsp_start for z in jobs)
    hi = min(z.received-z.dsp_end for z in jobs)
    if lo > hi:
        return None
    counts = dict(grid=0, prepare=0, store=0)
    for batch, slots, phases, _ in batches:
        if batch.audit:
            continue
        for z in slots:
            begin = z.dsp_start + hi + z.invalidate + margin
            end = z.dsp_end + lo - z.flush - margin
            def intersects(a, b):
                return max(a, begin) < min(b, end)
            counts['grid'] += intersects(batch.start, batch.end)
            counts['prepare'] += any(intersects(a,b) for _,a,b,_,_ in phases)
            counts['store'] += any(intersects(c,d) for _,_,_,c,d in phases)
    return lo, hi, counts


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['gpu', 'parallel', 'audit', 'serial'])
    parser.add_argument('log', type=Path)
    parser.add_argument('--kernel', type=Path)
    parser.add_argument('--broker', action='store_true', help='verify a daemon client trace, without direct mapping proof')
    args = parser.parse_args()
    if args.broker and args.kernel:
        parser.error('broker kernel samples require an independently verified sequence offset')
    result = check(args.log.read_text().splitlines(), args.mode, broker=args.broker)
    accepted = [(b, s) for b, slots, *_ in result if not b.audit for s in slots]
    print('batches', len(result), 'used_slots', len(accepted),
          'enclosed', sum(s.enclosed(b.start, b.end) for b, s in accepted),
          'overlap_timing_test', sum(s.intersects(b.start, b.end) for b, s in accepted))
    if result:
        print('offset_and_estimated_panel_overlaps', clock_bounds(result))
    if args.kernel:
        print('matched_kernel_samples', len(match_kernel(args.kernel.read_text().splitlines(), result)))
