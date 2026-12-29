# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Lower static pointwise convolutions inside an already bounded MIL stage.

MIL conv tensors are NCHW. A preceding NHWC->NCHW transpose can be
bypassed for the matrix input, even when the original has other uses.
All names are SSA values. Bias stays after the contraction, before any
original activation. A non-unit step, grouping or unknown layout stays
as conv. No slicing through the reduction dimension.
"""

import json
import math
from collections import Counter, defaultdict

if __package__:
    from .matrix_ops import MatrixOps
else:
    from matrix_ops import MatrixOps


def projection(inputs, output, types, literals):
    """Return (batch, planes, rows, columns, channels) or None."""
    if set(inputs) - {
        "x",
        "weight",
        "bias",
        "pad",
        "pad_type",
        "dilations",
        "groups",
        "strides",
    }:
        return None
    if (
        any(len(v) != 1 for v in inputs.values())
        or not {"x", "weight"} <= inputs.keys()
    ):
        return None

    def literal(key, default):
        return literals.get(inputs[key][0]) if key in inputs else default

    if (
        literal("pad_type", "valid") not in ("valid", "custom", "same", "same_lower")
        or literal("pad", [0] * 4) != [0] * 4
        or literal("groups", 1) != 1
        or literal("strides", [1, 1]) != [1, 1]
        or literal("dilations", [1, 1]) != [1, 1]
    ):
        return None
    if any(values[0] not in types for values in inputs.values()):
        return None
    if literal("pad_type", "valid") == "custom" and "pad" not in inputs:
        return None
    t, x = types[inputs["x"][0]]
    tw, w = types[inputs["weight"][0]]
    if t != "fp16" or t != tw or len(x) != 4 or len(w) != 4 or w[2:] != (1, 1):
        return None
    b, c, h, r = x
    m = w[0]
    if w[1] != c or output != (t, (b, m, h, r)) or min(*x, m) <= 0:
        return None
    if "bias" in inputs and types[inputs["bias"][0]] != (t, (m,)):
        return None
    # Avoid extra transposes on small or unsupported GPU-only grids.
    if c % 32 or m <= 64 or b * h * r * c * m < (1 << 25):
        return None
    if max(b * h * r, c, m) > 0x7FFFFFFF:
        return None
    return b, h, r, m, c


def last_consumer(graph, exports):
    """Pin exported tensors and extend views through all downstream aliases."""
    last = dict.fromkeys(exports, len(graph))
    # Only a known materializing consumer terminates an alias chain.
    # Treat unknown operations like views, even across multiple outputs.
    materializes = {"conv", "linear", "matmul", "add", "mul", "sub", "einsum"}
    for pos in range(len(graph) - 1, -1, -1):
        op, outputs, refs, _ = graph[pos]
        end = pos
        if op not in materializes:
            end = max(
                (last.get(name, len(graph)) for name in outputs), default=len(graph)
            )
        for args in refs.values():
            for name in args:
                last[name] = max(last.get(name, pos), end)
    return last


def fits_grid(rows, columns, depth, streaming):
    """Match bounded queue work. No batch or reduction is unrolled in MIL."""
    if 2 * max(rows * columns, rows * depth, depth * columns) > 0xFFFFFFFF:
        return False
    panels = math.ceil(columns / 1024) * math.ceil(depth / 1024)
    if panels <= 4 and rows <= 4 * 512:
        return True
    # StreamPlan budgets the offloaded suffix. One full row band must
    # fit. The GPU may retain any longer prefix without growing the arena.
    return (
        streaming
        and rows >= 512
        and rows % 32 == 0
        and not 0 < columns % 1024 < 8
        and panels <= 256
    )


def lower(
    graph, types, attribute, *, workspace=64 << 20, exports=None, streaming=False
):
    """Work on SSA operations. Never change a user-visible stage interface."""
    builder = MatrixOps(types, "projection")
    result, types = builder.graph, builder.types
    matrices = {}
    literals = {}
    permutations = {}
    palettes = {}
    reads = Counter(
        ref for _, _, inputs, _ in graph for args in inputs.values() for ref in args
    )
    # Without an explicit stage interface assume all results escape.
    last = last_consumer(graph, exports) if exports is not None else {}
    releases = defaultdict(int)

    for pos, item in enumerate(graph):
        workspace += releases.pop(pos, 0)
        op, outputs, refs, attrs = item
        out = next(iter(outputs))
        if op == "constexpr_lut_to_dense" and not refs and len(outputs) == 1:
            palettes[out] = len(result)
        if op == "const":
            for a in attribute.finditer(attrs):
                if (
                    a[1] == "val"
                    and a[2] in ("int32", "string")
                    and not a[4].startswith("BLOBFILE")
                ):
                    literals[out] = json.loads(a[4])
        if (
            op == "transpose"
            and "perm" in refs
            and literals.get(refs["perm"][0]) == [0, 3, 1, 2]
        ):
            permutations[out] = refs["x"][0]
        dims = (
            projection(refs, outputs[out], types, literals)
            if op == "conv" and len(outputs) == 1
            else None
        )
        if not dims:
            result.append(item)
            continue
        b, h, r, m, c = dims
        rows = b * h * r
        # Do not unroll spatial maps in MIL. The Metal scheduler can
        # bound its tail independently, without replicating weight users
        # and forcing the compiler to allocate every intermediate tile.
        x = refs["x"][0]
        # Charge even intermediate outputs that may fuse away. Charge
        # each spatial permutation once. A low FLOP/byte contraction
        # rarely repays a round trip through a new layout.
        temp = 2 * rows * (m + (0 if x in matrices else c))
        traffic = c * m + rows * (c + m)
        if (
            not fits_grid(rows, m, c, streaming)
            # A row tail must preserve the last workgroup. A 32-row
            # boundary is necessary even for the smaller grid variant.
            # The driver checks the actual (32 or 64) stride again.
            or (rows > 512 and (rows % 32 or (512 - 64) * c * m < (1 << 25)))
            or temp > workspace
            or rows * c * m < 128 * traffic
        ):
            result.append(item)
            continue
        workspace -= temp
        # This is a bound on additional live layout tensors in SSA
        # order, not on the compiler's heap. An operation must fit with
        # its inputs still live. Each shared transpose is charged once.
        if last:
            if x not in matrices:
                releases[last[x] + 1] += 2 * rows * c
            releases[last.get(out, len(graph)) + 1] += 2 * rows * m
        # Share one spatial permutation among sibling projections.
        if x not in matrices:
            nhwc = permutations.get(x)
            if types.get(nhwc) != ("fp16", (b, h, r, c)):
                nhwc = builder.one(
                    "transpose", (b, h, r, c), x=[x], perm=builder.const([0, 2, 3, 1])
                )
            matrices[x] = builder.reshape(nhwc, (rows, c))
        weight = refs["weight"][0]
        # Remove singleton kernel axes in the palette descriptor itself.
        # No decoding, byte changes, new use or duplicated weight file.
        # A weight used elsewhere keeps its original layout.
        folded = False
        if weight in palettes and reads[weight] == 1 and weight not in (exports or ()):
            pos = palettes[weight]
            tag, _, args, fields = result[pos]
            old = f"shape = tensor<uint32, [4]>([{m}, {c}, 1, 1])"
            if fields.endswith(old) and fields[: -len(old)].endswith(", "):
                new = f"shape = tensor<uint32, [2]>([{m}, {c}])"
                types[weight] = ("fp16", (m, c))
                result[pos] = (
                    tag,
                    {weight: types[weight]},
                    args,
                    fields[: -len(old)] + new,
                )
                folded = True
        if not folded:
            weight = builder.reshape(weight, (m, c))
        product = builder.matmul(matrices[x], weight, (rows, m), transpose_y=True)
        if "bias" in refs:
            product = builder.one("add", (rows, m), x=[product], y=refs["bias"])
        hwc = builder.reshape(product, (b, h, r, m))
        builder.one(
            "transpose",
            (b, m, h, r),
            dest=out,
            x=[hwc],
            perm=builder.const([0, 3, 1, 2]),
        )
    return result
