# SPDX-License-Identifier: BSD-2-Clause-Patent
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools.EldenMetalNPU.runtime.check_queue import check, clock_bounds, match_kernel


class ResidentQueue(unittest.TestCase):
    driver = 'TEST Metal driver: ExperimentAdrenoDevice Adreno 830'
    log = [
        driver,
        'DMA mapped bytes=16777216 prior=7',
        'DMA Metal alias=1 pack=1 store=1',
        'LOAD 431 1000 896 0 0 0 250 180 64 1',
        'PHASE 8 80 100 0 0',
        'SLOT 8 0 20 0 120 310 180 170 0 140 20 150 10 9700 9880 80',
        'RING 8 1 431 1000 896 64 1 1 110 400 330 420 500 10 0 0.0002 0.001',
        'LOAD 431 1000 896 2000 180 0 200 120 64 1',
        'PHASE 9 600 620 875 900',
        'SLOT 9 0 20 25 650 850 180 170 0 140 20 150 10 10200 10380 600',
        'RING 9 1 431 1000 896 64 0 1 630 860 854 870 921 10 0 0.0002 0.001',
    ]

    def test_gpu_only_and_overlap(self):
        self.assertEqual(check([self.driver], 'gpu'), [])
        batches = check(self.log, 'parallel')
        b, slots, *_ = batches[-1]
        self.assertTrue(slots[0].enclosed(b.start, b.end))
        self.assertFalse(slots[0].enclosed(680, 840))
        self.assertTrue(slots[0].intersects(680, 840))
        self.assertFalse(slots[0].intersects(790, 840))
        self.assertIsNone(clock_bounds([]))
        self.assertIsNone(clock_bounds(batches))  # The two offset ranges are disjoint.
        aligned = [s.replace('10200 10380', '10230 10410') for s in self.log]
        runs = check(aligned, 'parallel')
        self.assertEqual(clock_bounds(runs), (-9580, -9570, dict(grid=1, prepare=0, store=0)))
        self.assertEqual(clock_bounds(runs, margin=80)[2]['grid'], 0)
        wrapped = [s.replace('10200 10380', '4294967256 140') for s in self.log]
        self.assertIsNone(clock_bounds(check(wrapped, 'parallel')[1:]))
        for mode in ['gpu', 'serial', 'audit']:
            with self.assertRaises(ValueError):
                check(self.log, mode)

    def test_invalid_trace(self):
        for a,b in [('alias=1','alias=0'), ('SLOT 9 0','SLOT 9 1'), ('150 10 10200','150 90 10200'),
                    ('875 900','0 0'), ('0.0002','nan'), ('64 0 1','64 0 0')]:
            with self.assertRaises(ValueError):
                check([s.replace(a,b) for s in self.log], 'parallel')
        with self.assertRaises(ValueError):
            check(self.log[:-1], 'parallel')

    def test_kernel_samples(self):
        records = check(self.log, 'parallel')
        sample = 'queue seq=9 slot=0 batch=1 elapsed_us=180 wait_us=170 polls=25 dsp_us=140'
        self.assertEqual(match_kernel([sample], records), {9: (1,25)})
        with self.assertRaises(ValueError):
            match_kernel([sample.replace('140','139')], records)

    def test_row_bands(self):
        plan = 15 | (31 << 4) | (27 << 9)
        lines = self.log[:3] + [
            'LOAD 1024 1000 896 0 0 0 250 180 64 2',
            'PHASE 8 80 100 410 435',
            'SLOT 8 0 20 25 120 310 180 170 0 140 20 150 10 9700 9880 80',
            'PHASE 9 600 620 875 900',
            'SLOT 9 0 20 25 650 850 180 170 0 140 20 150 10 10200 10380 600',
            'BANDS 8 bands=2 slots=1 gpu_rows=64 submits=4 prefix_us=290 convert_us=90 service_us=360 total_us=841',
            'RING 8 2 1024 1000 896 64 1 1 110 400 310 910 921 11 0 0.0002 0.001',
            f'TILES 8 0 {plan} {plan}',
        ]
        def replace(old, new):
            return [s.replace(old, new) for s in lines]

        follow = [s.replace(' 8 ', ' 10 ').replace(' 9 ', ' 11 ').replace('64 1 1 ', '64 0 1 ')
                  for s in lines[3:]]
        runs = check(lines + follow, 'parallel')
        self.assertEqual([r[0].count for r in runs], [2, 2])
        for a, b in [('SLOT 9 0', 'SLOT 9 1'), ('bands=2', 'bands=3'), ('gpu_rows=64', 'gpu_rows=70'),
                     ('gpu_rows=64', 'gpu_rows=2112'),
                     ('submits=4', 'submits=3'), ('service_us=360', 'service_us=361'),
                     ('410 435', '395 420'), ('410 435', '590 615'), ('0.0002', 'nan'),
                     (f'{plan} {plan}', f'{plan} {plan+16384}')]:
            with self.subTest(field=a), self.assertRaises(ValueError):
                check(replace(a, b) + follow, 'parallel')
        with self.assertRaises(ValueError):
            check([s for s in lines if not s.startswith('BANDS ')], 'parallel')
        with self.assertRaises(ValueError):
            check(self.log + [lines[8]], 'parallel')

    def test_streams_reuse_slots_not_logical_tiles(self):
        def trace(rows, cols, depth, jobs):
            # Independent physical order: (column, depth, is_store).
            count = sum(map(len, jobs))
            result = self.log[:7]+[f'LOAD {rows} {cols} {depth} 0 0 0 250 180 64 {count}']
            plans = []
            seq, base, convert = 9, 600, 0
            for wave in jobs:
                for slot, (col, k, store) in enumerate(wave):
                    a = base+slot*10
                    sent = base+64+slot
                    received = sent+180
                    c = base+260+slot*10 if store else 0
                    result.append(f'PHASE {seq} {a} {a+10} {c} {c+10 if store else 0}')
                    stamp = 10000+seq*200
                    result.append(f'SLOT {seq} {slot} 10 {10*store} {sent} {received} 180 170 0 140 20 150 10 {stamp} {stamp+180} {a}')
                    convert += 10+10*store
                    m = min(1024, cols-col*1024)
                    d = min(1024, depth-k*1024)
                    plans.append(str(15 | ((m-1)//32 << 4) | ((d-1)//32 << 9)))
                    seq += 1
                base += 320
            result.append(f'STREAM 9 bands={rows//512} waves={len(jobs)} gpu_rows=64 submits={len(jobs)+2} '
                          f'prefix_us=110 convert_us={convert} service_us={180*count} total_us={base-600}')
            result.append(f'RING 9 {count} {rows} {cols} {depth} 64 0 1 650 760 {base-70} {base-10} {base} 0 0 0.0001 0.001')
            # Add tile evidence for both the calibration and the stream.
            result.insert(7, 'TILES 8 0 '+str(13 | (31 << 4) | (27 << 9)))
            return result+['TILES 9 0 '+' '.join(plans)]

        deep = trace(512, 704, 4128, [[(0, j, j == 3) for j in range(4)], [(0, 4, True)]])
        wide = trace(1024, 2304, 1280, [[(0, 0, False), (0, 1, True), (1, 0, False), (1, 1, True)]]*2 +
                     [[(2, 0, False), (2, 1, True)]]*2)
        for lines in [deep, wide]:
            self.assertEqual(len(check(lines, 'parallel')), 2)
            for old, new in [('STREAM 9', 'UNKNOWN 9'), ('SLOT 13 0', 'SLOT 13 1'),
                             ('gpu_rows=64', 'gpu_rows=32'), ('SLOT 12 3 10 10', 'SLOT 12 3 10 0')]:
                with self.subTest(field=old), self.assertRaises(ValueError):
                    check([s.replace(old, new) for s in lines], 'parallel')
            with self.assertRaises(ValueError):
                check(lines[:-1]+[lines[-1].rsplit(' ', 1)[0]+' 0'], 'parallel')
            with self.assertRaises(ValueError):
                check([s for s in lines if not s.startswith('TILES ')], 'parallel')

    def test_broker_is_explicit(self):
        lines = [self.driver, 'DMA Metal ready=1 pack=1 store=1'] + self.log[3:]
        self.assertEqual(len(check(lines, 'parallel', broker=True)), 2)
        with self.assertRaises(ValueError):
            check(lines, 'parallel')
        with self.assertRaises(ValueError):
            check(self.log, 'parallel', broker=True)

    def test_planes_and_tiles(self):
        plan = (431-1)//32 | (31 << 4) | (27 << 9)
        lines = self.log[:7]+[f'TILES 8 0 {plan}']+self.log[7:]+[f'TILES 9 16384 {plan+16384}']
        self.assertEqual(len(check(lines, 'parallel')), 2)
        for bad in [f'TILES 9 0 {plan+1}', f'TILES 9 32768 {plan}', 'TILES 10 0 0']:
            with self.assertRaises(ValueError):
                check(lines[:-1]+[bad], 'parallel')
        jobs = ['BJOB 10 0 120 10 40 5 50 10', 'BJOB 11 1 130 20 40 5 50 10',
                'BATCH_RUN 10 256 256 256 8 2 1 1 400 130 600 0.0002 0.01']
        self.assertEqual(len(check(lines+jobs, 'parallel')), 2)
        for old, new in [('11 1', '11 2'), ('130 600', '129 600'), ('0.0002 0.01', 'nan 0.01')]:
            with self.assertRaises(ValueError):
                check(lines+[j.replace(old,new) for j in jobs], 'parallel')
        with self.assertRaises(ValueError):
            check(lines+jobs[:-1], 'parallel')


class MetalPort(unittest.TestCase):
    def test_experiment_is_isolated(self):
        from tools.EldenMetalNPU.runtime import driver

        for isolated, reference in [(False, False), (True, True)]:
            with self.assertRaisesRegex(ValueError, 'isolated'):
                driver.build(None, None, None, None, isolated, reference, True)

    def test_wrong_source_does_not_write_to_output(self):
        from tempfile import TemporaryDirectory
        from tools.EldenMetalNPU.runtime import driver

        with TemporaryDirectory() as tmp:
            root = Path(tmp) / 'source'
            root.mkdir()
            out = Path(tmp) / 'experiment'
            with self.assertRaisesRegex(ValueError, driver.PIN):
                driver.stage(root, out, trial=True)
            self.assertFalse(out.exists())
            with self.assertRaisesRegex(ValueError, 'outside'):
                driver.stage(root, root / 'experiment', trial=True)
