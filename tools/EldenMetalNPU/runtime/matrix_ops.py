# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Emit view operations and matrix products in a statically typed MIL stage."""

import itertools
import json
import math


class MatrixOps:
    def __init__(self, types, prefix):
        self.types = types.copy()
        self.prefix = prefix
        self.graph = []
        self._constants = {}
        self._serial = itertools.count()

    def fresh(self):
        while True:
            name = f"{self.prefix}_{next(self._serial)}"
            if name not in self.types:
                return name

    def const(self, value):
        key = json.dumps(value)
        if key not in self._constants:
            name = self.fresh()
            kind = "bool" if isinstance(value, bool) else "int32"
            dim = (len(value),) if isinstance(value, list) else ()
            ty = (kind, dim)
            fields = f'name = tensor<string, []>("{name}"), val = tensor<{kind}, {list(dim)}>({key})'
            self.graph.append(("const", {name: ty}, {}, fields))
            self.types[name] = ty
            self._constants[key] = name
        return [self._constants[key]]

    def one(self, tag, dimensions, *, dest=None, dtype="fp16", **refs):
        name = dest or self.fresh()
        ty = (dtype, tuple(dimensions))
        self.types[name] = ty
        self.graph.append(
            (tag, {name: ty}, refs, f'name = tensor<string, []>("{name}")')
        )
        return name

    def reshape(self, x, shape, *, dest=None):
        if math.prod(self.types[x][1]) != math.prod(shape):
            raise ValueError("reshape volume")
        return self.one(
            "reshape",
            shape,
            dest=dest,
            dtype=self.types[x][0],
            x=[x],
            shape=self.const(list(shape)),
        )

    def matmul(self, x, y, shape, *, transpose_y=False):
        return self.one(
            "matmul",
            shape,
            dtype=self.types[x][0],
            x=[x],
            y=[y],
            transpose_x=self.const(False),
            transpose_y=self.const(transpose_y),
        )
