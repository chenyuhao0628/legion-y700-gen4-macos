#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Run the staged AIR lowering functions with checked, host-side lane values."""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2]))
from tools.EldenMetalNPU.runtime import air


def check(root):
    with tempfile.TemporaryDirectory() as scratch:
        tmp = Path(scratch)
        air.stage(root, tmp / "src")
        sources = tmp / "src" / "compiler"

        def definition(file, start):
            source = (sources / file).read_text()
            first = source.index(start)
            return source[first:source.index("\n}", first) + 2] + "\n"

        (tmp / "matrix.inc").write_text(
            definition("matrix.cpp", "struct Place {").rstrip() + ";\n" +
            definition("matrix.cpp", "template <class Open, class Add>"))
        (tmp / "tile.inc").write_text(definition("builtins.cpp", "Value copyTile("))
        for name in ("test_matrix_rows", "test_copy_tile"):
            subprocess.run(["xcrun", "clang++", "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror",
                            "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-I", tmp,
                            HERE / (name + ".cpp"), "-o", tmp / name], check=True)
            subprocess.run([tmp / name], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("turnip", type=Path)
    check(parser.parse_args().turnip.resolve())
