#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Compile the native service using the pinned build environment."""
from pathlib import Path
import re
import runpy

HERE = Path(__file__).resolve().parent


def sources():
    # Keep the RPC transport out of the probe, and all VM operations out of both diagnostic builds.
    modes = re.findall(r'^#define ELDEN_GUNYAH_MODE ([012])$', (HERE / 'EldenMode.h').read_text(), re.M)
    if len(modes) != 1:
        raise ValueError('stage an explicit Elden Gunyah mode')
    names = ['Sm8750Gunyah.cpp', 'GunyahRm.cpp', 'GunyahMachine.cpp']
    return [HERE / n for n in names[:int(modes[0]) + 1]]


if __name__ == '__main__':
    drivers = runpy.run_path('/project/tools/build-support/drivers.py')
    drivers['compile_driver']('Sm8750Gunyah', sources(), [HERE, drivers['INCLUDE']],
                              descriptor=HERE / 'Sm8750Gunyah.json')
