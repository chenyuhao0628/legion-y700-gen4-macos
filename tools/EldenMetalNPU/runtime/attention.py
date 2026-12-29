# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Contract closed, single-use attention chains in a static MIL stage.

Drop one shared unit axis by view, retaining the original matrix order.
Emit each head at its last contraction. This avoids creating all heads'
score matrices at once, without stacking heads or changing softmax precision.
A separate opt-in pass splits native unmasked attention on the query axis.
Neither pass replaces the full softmax reduction with partial probabilities.
"""

import json
import math
import re
from collections import Counter

if __package__:
    from .matrix_ops import MatrixOps
else:
    from matrix_ops import MatrixOps


def contraction(op, types, literals):
    """Recognize [B,M,1,K] @ [B,K,1,N] for arbitrary distinct labels."""
    tag, outputs, refs, _ = op
    if (
        tag != "einsum"
        or len(outputs) != 1
        or set(refs) != {"equation", "values"}
        or len(refs["equation"]) != 1
        or len(refs["values"]) != 2
    ):
        return None
    equation = literals.get(refs["equation"][0])
    if not isinstance(equation, str) or not re.fullmatch(
        r"[a-zA-Z]{4},[a-zA-Z]{4}->[a-zA-Z]{4}", equation
    ):
        return None
    left, right, out = re.split(",|->", equation)
    b, m, h, k = left
    n = right[-1]
    if len(set(left + n)) != 5 or right != b + k + h + n or out != b + m + h + n:
        return None
    x, y = refs["values"]
    a, c = types.get(x), types.get(y)
    if (
        not a
        or not c
        or a[0] != "fp16"
        or c[0] != "fp16"
        or len(a[1]) != 4
        or len(c[1]) != 4
    ):
        return None
    batch, rows, heads, depth = a[1]
    cols = c[1][-1]
    shape = (batch, rows, 1, cols)
    if (
        heads != 1
        or c[1] != (batch, depth, 1, cols)
        or next(iter(outputs.values())) != ("fp16", shape)
        or min(*shape, depth) <= 0
        or 2 * max(map(math.prod, (a[1], c[1], shape))) > 0xFFFFFFFF
    ):
        return None
    return x, y


def query_block(refs, dest, source, types, literals, budget, remaining):
    """Only split complete query rows of softmax(Q K^T) V. Never split keys."""

    def product(args, transpose):
        return (
            args
            and literals.get(args.get("transpose_x")) is False
            and literals.get(args.get("transpose_y")) is transpose
        )

    keys = {"x", "y", "transpose_x", "transpose_y"}
    if set(refs) != keys or any(len(x) != 1 for x in refs.values()):
        return None
    tail = {k: v[0] for k, v in refs.items()}
    if not product(tail, False):
        return None
    sm = source(tail["x"], "softmax", {"x", "axis"})
    if not sm:
        return None
    head = source(sm["x"], "matmul", keys)
    if not product(head, True):
        return None
    query, key, value = head["x"], head["y"], tail["y"]
    if any(name not in types for name in (query, key, value, dest, sm["x"], tail["x"])):
        return None
    # Changing the row count can change a backend's FP16 reduction
    # accuracy. Keep the unfactored FP16 graph until that path is qualified.
    dtype, q = types[query]
    if (
        dtype != "fp32"
        or len(q) not in (3, 4)
        or literals.get(sm["axis"]) not in (-1, len(q) - 1)
    ):
        return None
    batch, rows, depth = q[:-2], q[-2], q[-1]
    k, v = types[key][1], types[value][1]
    if len(k) != len(q) or len(v) != len(q):
        return None
    length, width = k[-2], v[-1]
    score = (dtype, (*batch, rows, length))
    if (
        types[key] != (dtype, (*batch, length, depth))
        or types[value] != (dtype, (*batch, length, width))
        or types[sm["x"]] != score
        or types[tail["x"]] != score
        or types[dest] != (dtype, (*batch, rows, width))
        or min(*q, length, width) <= 0
        or max(*q, length, width) > 0x7FFFFFFF
    ):
        return None
    unit = math.prod(batch) * 4
    # Reserve bounded extra layout space for the sliced query and the
    # contexts that must survive to concat. Reject excessive node growth.
    block = budget // (unit * length)
    if (
        block >= rows
        or not block
        or rows > block * remaining
        or unit * (rows * width + block * depth) > budget
    ):
        return None
    return (query, key, value, dest, block), (sm["x"], tail["x"])


def emit_blocks(emit, query, key, value, dest, block):
    dtype, shape = emit.types[query]
    batch, rows, depth = shape[:-2], shape[-2], shape[-1]
    length = emit.types[key][1][-2]
    output = emit.types[dest][1]
    parts = []
    for i in range(0, rows, block):
        count = min(rows - i, block)
        window = (*batch, count, depth)
        scores = (*batch, count, length)
        start = [0] * len(batch) + [i, 0]
        view = emit.one(
            "slice_by_size",
            window,
            dtype=dtype,
            x=[query],
            begin=emit.const(start),
            size=emit.const(list(window)),
        )
        score = emit.matmul(view, key, scores, transpose_y=True)
        p = emit.one("softmax", scores, dtype=dtype, x=[score], axis=emit.const(-1))
        parts.append(emit.matmul(p, value, (*batch, count, output[-1])))
    emit.one(
        "concat",
        output,
        dtype=dtype,
        dest=dest,
        values=parts,
        axis=emit.const(len(batch)),
        interleave=emit.const(False),
    )


def lower(graph, types, attribute, exports, *, query_bytes=0):
    """Lower einsum pairs or, with a score budget, native matrix pairs."""
    remaining = 16  # bounded number of extra query windows per stage
    readers = Counter(
        x for _, _, refs, _ in graph for args in refs.values() for x in args
    )
    readers.update(iter(exports))
    literals = {}
    producer = {}
    omitted = set()
    groups = {}
    barrier = -1
    allowed = (
        {"const", "softmax", "matmul", "transpose"}
        if query_bytes
        else {"const", "einsum", "mul", "softmax"}
    )

    def source(name, kind, keys):
        pos = producer.get(name, -1)
        if pos <= barrier or pos >= i or readers[name] != 1:
            return None
        tag, _, refs, _ = graph[pos]
        if (
            tag == kind
            and set(refs) == keys
            and all(len(v) == 1 for v in refs.values())
        ):
            return {key: v[0] for key, v in refs.items()}
        return None

    # Do not move a producer across an opaque operation or another stage.
    for i, item in enumerate(graph):
        op, outputs, refs, attrs = item
        if op not in allowed or len(outputs) != 1:
            barrier = i
            continue
        dest = next(iter(outputs))
        producer[dest] = i
        if op == "const" and not refs:
            for a in attribute.finditer(attrs):
                if (
                    a[1] == "val"
                    and a[2] in ("string", "int32", "bool")
                    and not a[3]
                    and outputs[dest] == (a[2], ())
                    and not a[4].startswith("BLOBFILE")
                ):
                    literals[dest] = json.loads(a[4])
            continue
        if query_bytes:
            if op == "matmul":
                match = query_block(
                    refs, dest, source, types, literals, query_bytes, remaining
                )
                if match:
                    args, hidden = match
                    groups[i] = args
                    remaining -= math.ceil(types[dest][1][-2] / args[-1])
                    omitted.update(producer[x] for x in hidden)
            continue
        product = contraction(item, types, literals)
        if not product:
            continue
        value, probs = product
        sm = source(probs, "softmax", {"axis", "x"})
        if not sm or literals.get(sm["axis"]) not in (1, -3):
            continue
        scaled = sm["x"]
        mul = source(scaled, "mul", {"x", "y"})
        if not mul:
            continue
        score, scale = mul["x"], mul["y"]
        if types.get(scale) != ("fp16", ()):
            continue
        start = producer.get(score, -1)
        if (
            start <= barrier
            or start >= i
            or start in groups
            or readers[score] != 1
            or not (types[score] == types[scaled] == types[probs])
        ):
            continue
        inputs = contraction(graph[start], types, literals)
        if not inputs:
            continue
        # Holding both multiplicands to the second product must not
        # reserve more elements than the outstanding score they replace.
        if sum(math.prod(types[x][1]) for x in inputs) > math.prod(types[score][1]):
            continue
        groups[i] = (*inputs, scale, value, dest)
        omitted.update((start, producer[scaled], producer[probs]))

    if not groups:
        return graph, 0
    emit = MatrixOps(types, "query" if query_bytes else "attention")

    def compact(name):
        b, m, _, n = types[name][1]
        return emit.reshape(name, (b, m, n))

    for i, item in enumerate(graph):
        if i in omitted:
            continue
        if i not in groups:
            emit.graph.append(item)
            continue
        if query_bytes:
            emit_blocks(emit, *groups[i])
            continue
        key, query, scale, value, dest = groups[i]
        batch, channels, _, width = types[dest][1]
        shape = (batch, types[key][1][1], width)
        score = emit.matmul(compact(key), compact(query), shape)
        scaled = emit.one("mul", shape, x=[score], y=[scale])
        probs = emit.one("softmax", shape, x=[scaled], axis=emit.const(1))
        context = emit.matmul(compact(value), probs, (batch, channels, width))
        emit.reshape(context, types[dest][1], dest=dest)
    return emit.graph, len(groups)
