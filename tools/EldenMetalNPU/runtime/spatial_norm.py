# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Recognise non-affine spatial normalization in a static FP32 MIL program."""

import itertools
import json
import math
from collections import Counter


def fuse(ops, constants, types, final, attr):
    """Keep the original reduction domain and epsilon, without affine terms.

    Match only a complete contiguous chain, with no escaping intermediate
    values. Flattening adjacent spatial axes preserves the linear order of
    each (batch, channel) group. Instance normalization operates on rank 4.
    New constants are local to this conversion. Existing constants may be
    shared with other operations and must never be mutated.
    """
    readers = Counter(
        name for _, _, refs, _ in ops for group in refs.values() for name in group
    )
    readers.update(final)
    serial = itertools.count()

    def fresh():
        while True:
            key = f"spatial_norm_{next(serial)}"
            if key not in types:
                return key

    def literal(name, t):
        const = constants.get(name)
        if not const or const[0] != "const" or types[name][0] != t:
            return None
        for m in attr.finditer(const[3]):
            if (
                m[1] == "val"
                and m[2] == t
                and not m[4].startswith("BLOBFILE")
                and m[3] == ", ".join(map(str, types[name][1]))
            ):
                if t == "fp32":
                    return float.fromhex(m[4]) if m[4].startswith("0x") else None
                return json.loads(m[4])

    def shape_arg(shape):
        name = fresh()
        types[name] = ("int32", (len(shape),))
        fields = f'name = tensor<string, []>("{name}"), val = tensor<int32, [{len(shape)}]>({list(shape)})'
        constants[name] = ("const", {name: types[name]}, {}, fields)
        return [name]

    def match(group):
        if tuple(o[0] for o in group) != (
            "reduce_mean",
            "sub",
            "square",
            "reduce_mean",
            "add",
            "sqrt",
            "real_div",
        ):
            return
        if any(
            len(out) != 1 or any(len(v) != 1 for v in refs.values())
            for _, out, refs, _ in group
        ):
            return
        names = [next(iter(o[1])) for o in group]
        if [readers[n] for n in names[:-1]] != [1, 2, 1, 1, 1, 1]:
            return
        mean, centered, square, variance, regularized, stddev, out = names
        refs = [{k: v[0] for k, v in op[2].items()} for op in group]
        x = refs[0].get("x")
        if x not in types or types[x][0] != "fp32":
            return
        shape = types[x][1]
        if not 3 <= len(shape) <= 5 or max(*shape, math.prod(shape[2:-1])) > 0x7FFFFFFF:
            return
        reduced = ("fp32", shape[:2] + (1,) * (len(shape) - 2))
        if any(
            types[n] != reduced for n in (mean, variance, regularized, stddev)
        ) or any(types[n] != types[x] for n in (centered, square, out)):
            return
        for i, src in ((0, x), (3, square)):
            r = refs[i]
            if (
                set(r) != {"x", "keep_dims", "axes"}
                or r["x"] != src
                or types.get(r["keep_dims"]) != ("bool", ())
                or types.get(r["axes"]) != ("int32", (len(shape) - 2,))
                or literal(r["keep_dims"], "bool") is not True
                or literal(r["axes"], "int32") != list(range(2, len(shape)))
            ):
                return
        if refs[1:3] != [{"x": x, "y": mean}, {"x": centered}] or refs[5:] != [
            {"x": regularized},
            {"x": centered, "y": stddev},
        ]:
            return
        eps = refs[4].get("y")
        if refs[4] != {"x": variance, "y": eps} or types.get(eps) != ("fp32", ()):
            return
        value = literal(eps, "fp32")
        if value is None or not 0 < value < math.inf:
            return
        target = (*shape[:2], math.prod(shape[2:-1]), shape[-1])

        def tmp(kind, inputs):
            name = fresh()
            types[name] = ("fp32", target)
            return (
                kind,
                {name: types[name]},
                inputs,
                f'name = tensor<string, []>("{name}")',
            )

        pre = tmp("reshape", {"x": [x], "shape": shape_arg(target)})
        norm = tmp("instance_norm", {"x": list(pre[1]), "epsilon": [eps]})
        post = (
            "reshape",
            group[-1][1],
            {"x": list(norm[1]), "shape": shape_arg(shape)},
            group[-1][3],
        )
        return pre, norm, post

    i = 0
    while i < len(ops):
        replacement = match(ops[i : i + 7]) if ops[i][0] == "reduce_mean" else None
        if replacement:
            yield from replacement
            i += 7
        else:
            yield ops[i]
            i += 1
