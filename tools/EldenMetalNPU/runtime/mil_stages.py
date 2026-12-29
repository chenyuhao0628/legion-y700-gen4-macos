#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Build opt-in, bounded-lifetime Core ML pipelines from static MIL programs.

Use the compiler shipped with Xcode and coremltools' protobuf definitions.
Only linear, statically typed, single-function MIL with one weight file is
accepted. The source is read-only. A failed conversion leaves no output.
The budget controls stage placement, not a guarantee of total wired memory.
"""

import argparse
import hashlib
import itertools
import json
import math
import os
import re
import shutil
import struct
import subprocess
import tempfile
from collections import defaultdict
from pathlib import Path

var = re.compile(r"tensor<(\w+), \[([0-9, ]*)\]> (\w+)")
attr = re.compile(
    r'(\w+) = tensor<(\w+), \[([0-9, ]*)\]>\((BLOBFILE\(.*?\)\)|\[.*?\]|"[^"]*"|[^)]+)\)(?:, |$)'
)
argument = re.compile(r"(\w+) = (\([\w, ]+\)|\w+)(?:, |$)")


def dims(d):
    shape = tuple(int(t) for t in d.split(", ")) if d else ()
    if any(t <= 0 for t in shape):
        raise ValueError("A positive static shape is required")
    return shape


def scan(text):
    bindings = var.findall(text)
    if (
        not bindings
        or ", ".join(f"tensor<{t}, [{d}]> {name}" for t, d, name in bindings) != text
    ):
        raise ValueError("Unsupported tensor declarations")
    result = {name: (t, dims(d)) for t, d, name in bindings}
    if len(result) != len(bindings):
        raise ValueError("Duplicate tensor")
    return result


def typevar(tensor, t, shape):
    from coremltools.proto import MIL_pb2 as mil

    tensor.dataType = mil.DataType.Value(
        {"fp32": "FLOAT32", "fp16": "FLOAT16"}.get(t, t.upper())
    )
    tensor.rank = len(shape)
    for d in shape:
        tensor.dimensions.add().constant.size = d


def varout(v, name, ty):
    v.name = name
    typevar(v.type.tensorType, *ty)


def feature(group, name, ty):
    t, shape = ty
    f = group.add()
    f.name = name
    f.type.multiArrayType.shape.extend(shape)
    f.type.multiArrayType.dataType = {"fp16": 65552, "fp32": 65568, "int32": 131104}[t]


def decode(a, t, shape, value):
    typevar(a.type.tensorType, t, shape)
    if value.startswith("BLOBFILE("):
        m = re.fullmatch(
            r'BLOBFILE\(path = tensor<string, \[\]>\("(@model_path/weights/weight.bin)"\), offset = tensor<uint64, \[\]>\(([0-9]+)\)\)',
            value,
        )
        if not m:
            raise ValueError("Only a relative weights/weight.bin is supported")
        a.blobFileValue.fileName = m[1]
        a.blobFileValue.offset = int(m[2])
        return
    out = a.immediateValue.tensor
    if t in ("fp16", "fp32"):
        nums = [float.fromhex(v) for v in value.strip("[]").split(", ")]
        if t == "fp16":
            out.bytes.values = struct.pack(f"<{len(nums)}e", *nums)
        else:
            out.floats.values.extend(nums)
    else:
        vals = json.loads(value)
        if not isinstance(vals, list):
            vals = [vals]
        if t == "uint32":
            out.bytes.values = struct.pack(f"<{len(vals)}I", *vals)
        else:
            getattr(
                out, {"string": "strings", "int32": "ints", "bool": "bools"}[t]
            ).values.extend(vals)


def parse(line):
    if not line.rstrip().endswith("];"):
        raise ValueError("Unsupported MIL operation")
    left, right = line.strip().split(" = ", 1)
    outputs = scan(left)
    head, attrs = right[:-2].split(")[", 1)
    op, args = head.split("(", 1)
    refs = {}
    for m in argument.finditer(args):
        if m[1] in refs:
            raise ValueError("Duplicate operation input")
        refs[m[1]] = m[2].strip("()").split(", ")
    if argument.sub("", args) or attr.sub("", attrs) or not outputs:
        raise ValueError(line[:180])
    return (op, outputs, refs, attrs)


def size(ty):
    return math.prod(ty[1]) * ({"fp16": 2, "fp32": 4}.get(ty[0], 4))


def plan(
    lines,
    limit,
    *,
    pointwise=False,
    live_workspace=False,
    spatial_norm=False,
    streaming_projections=False,
    attention_matmul=False,
    query_tiles=False,
):
    if streaming_projections and not (pointwise and live_workspace):
        raise ValueError("Streaming projections require pointwise and live workspace")

    if (
        len(lines) < 7
        or limit <= 0
        or lines[0].strip() != "program(1.0)"
        or not lines[3].strip().startswith("func main<ios17>(")
        or lines[-1].strip() != "}"
    ):
        raise ValueError("Expected one static ios17 MLProgram")
    if not lines[-2].strip().startswith("} -> ("):
        raise ValueError("Missing program outputs")

    head = lines[3].strip()
    if not head.endswith(") {"):
        raise ValueError("Missing function header")
    initial = scan(head.removeprefix("func main<ios17>(").removesuffix(") {"))
    final = lines[-2].split("-> (")[1].split(");")[0].split(", ")
    types = initial.copy()
    constants = {}
    ops = []
    last = {}
    for line in lines[4:-2]:
        data = parse(line)
        op, outputs, refs, _ = data
        for name in outputs:
            if name in types:
                raise ValueError(name)
        types.update(outputs)
        if not refs:
            if op not in ("const", "constexpr_lut_to_dense") or len(outputs) != 1:
                raise ValueError(op)
            constants[next(iter(outputs))] = data
            continue
        for name in itertools.chain.from_iterable(refs.values()):
            if name not in types:
                raise ValueError(name)
            last[name] = len(ops)
        ops.append(data)
    if not ops or not final or len(set(final)) != len(final):
        raise ValueError("Invalid program outputs")
    for name in final:
        if name not in types or name in constants or name in initial:
            raise ValueError("Expected a computed tensor output")
        last[name] = len(ops)
    if spatial_norm:
        if __package__:
            from .spatial_norm import fuse
        else:
            from spatial_norm import fuse
        before = len(ops)
        ops = list(fuse(ops, constants, types, final, attr))
        if before == len(ops):
            raise ValueError("No eligible spatial normalization chain")
        print("fused spatial norms", (before - len(ops)) // 4)
        last = {
            name: i
            for i, op in enumerate(ops)
            for values in op[2].values()
            for name in values
        }
        last.update(dict.fromkeys(final, len(ops)))
    # The live set determines the size of the hand-off between stages.
    # Prefer cuts late in a budget window when the live set is small.
    cuts = boundaries(ops, constants, types, last, limit)
    return encode(
        initial,
        final,
        ops,
        constants,
        types,
        last,
        cuts,
        pointwise=pointwise,
        live_workspace=live_workspace,
        streaming_projections=streaming_projections,
        attention_matmul=attention_matmul,
        query_tiles=query_tiles,
    )


def boundaries(ops, constants, types, last, limit):
    cuts = [0]
    live = set()
    scores = {}
    weight = 0
    seen = set()
    for i, (op, out, refs, attrs) in enumerate(ops):
        for name in itertools.chain.from_iterable(refs.values()):
            if name in constants and name not in seen:
                weight += size(types[name])
                seen.add(name)
        live.update(out)
        live = {name for name in live if last.get(name, -1) > i}
        peak = sum(size(types[name]) for name in live)
        # Leave room for indivisible parameters. If an earlier cut is
        # available, do not exceed the soft target by more than 1/16.
        if (
            weight > limit * 0.5
            and all(types[n][0] in ("fp16", "fp32") for n in live)
            and (weight <= limit + limit // 16 or not scores)
        ):
            scores[i + 1] = peak + max(0, limit - weight) // 6
        if weight > limit and scores and i + 1 < len(ops):
            cut = min(scores, key=scores.get)
            cuts.append(cut)
            scores = {}
            seen = set()
            weight = 0
            for o in ops[cut : i + 1]:
                for name in itertools.chain.from_iterable(o[2].values()):
                    if name in constants and name not in seen:
                        weight += size(types[name])
                        seen.add(name)
    cuts.append(len(ops))
    return cuts


def encode(
    initial,
    final,
    ops,
    constants,
    types,
    last,
    cuts,
    *,
    pointwise=False,
    live_workspace=False,
    streaming_projections=False,
    attention_matmul=False,
    query_tiles=False,
):
    from coremltools.proto import Model_pb2 as model

    result = model.Model(specificationVersion=8)
    for name in initial:
        feature(result.description.input, name, types[name])
    for name in final:
        feature(result.description.output, name, types[name])
    for lo, hi in itertools.pairwise(cuts):
        stage = result.pipeline.models.add(specificationVersion=8)
        stage.mlProgram.version = 1
        f = stage.mlProgram.functions["main"]
        f.opset = "CoreML7"
        b = f.block_specializations[f.opset]
        created = set()
        used = set()
        graph = []
        external = {}
        outs = {}
        # Copy constants only into stages where they are read. Only export
        # values with a downstream reader or a caller-visible output.
        for op in ops[lo:hi]:
            for name in itertools.chain.from_iterable(op[2].values()):
                if name in constants:
                    if name not in used:
                        graph.append(constants[name])
                        used.add(name)
                elif name not in created:
                    external[name] = types[name]
            created.update(op[1])
            for name in op[1]:
                if last.get(name, -1) >= hi:
                    outs[name] = types[name]
            graph.append(op)
        # One-stage graphs can be compiled directly. Keep the public
        # interface order, including unused function arguments.
        if len(cuts) == 2:
            external = initial
            outs = {name: types[name] for name in final}
        for name in external:
            feature(stage.description.input, name, types[name])
            varout(f.inputs.add(), name, types[name])
        for name in outs:
            feature(stage.description.output, name, types[name])
            b.outputs.append(name)
        stage.description.metadata.userDefined["weightBytes"] = str(
            sum(size(types[t]) for t in used)
        )
        if pointwise:
            if __package__:
                from .pointwise import lower
            else:
                from pointwise import lower
            before = sum(item[0] == "conv" for item in graph)
            graph = lower(
                graph,
                types,
                attr,
                exports=outs if live_workspace else None,
                streaming=streaming_projections,
            )
            print(
                "pointwise projections",
                before - sum(item[0] == "conv" for item in graph),
            )
        if attention_matmul or query_tiles:
            if __package__:
                from .attention import lower as lower_attention
            else:
                from attention import lower as lower_attention
            meta = stage.description.metadata.userDefined
            if query_tiles:
                graph, count = lower_attention(
                    graph, types, attr, outs, query_bytes=64 << 20
                )
                if count:
                    meta["queryTiles"] = str(count)
                print("tiled attention chains", count)
            if attention_matmul:
                graph, count = lower_attention(graph, types, attr, outs)
                if count:
                    meta["attentionMatmuls"] = str(count * 2)
                print("attention chains", count)
        for tag, outputs, refs, attrs in graph:
            o = b.operations.add()
            o.type = tag
            for name, ty in outputs.items():
                varout(o.outputs.add(), name, ty)
            for key, args in refs.items():
                for name in args:
                    o.inputs[key].arguments.add().name = name
            for m in attr.finditer(attrs):
                decode(o.attributes[m[1]], m[2], dims(m[3]), m[4])
        print(
            "stage",
            lo,
            hi,
            "MiB params/in/out",
            *(sum(size(types[t]) for t in seq) >> 20 for seq in [used, external, outs]),
        )
    return result


def compile_model(spec, folder, stem):
    path = folder / (stem + ".mlmodel")
    path.write_bytes(spec.SerializeToString(deterministic=True))
    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", str(path), str(folder)],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    path.unlink()
    return path.with_suffix(".mlmodelc")


def file_digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").digest()


def register(outer, stage, digest, stages, interface=None):
    key = hashlib.sha256(
        digest + stage.SerializeToString(deterministic=True)
    ).hexdigest()
    chain = outer.pipeline.models
    cost = int(stage.description.metadata.userDefined["weightBytes"])
    if chain:
        previous = chain[-1].customModel.parameters
        previous["next"].stringValue = key
        previous["nextBytes"].longValue = cost
    f = chain.add(specificationVersion=8)
    f.description.CopyFrom(stage.description if interface is None else interface)
    f.customModel.className = "EldenProgramStage"
    f.customModel.parameters["stage"].stringValue = key
    f.customModel.parameters["weightBytes"].longValue = cost
    return stages / (key + ".mlmodelc")


def externalize(stage, mode="filters"):
    """Lift large, read-only FP16 filters and optional matrix operands."""
    from coremltools.proto import MIL_pb2 as mil

    fn = stage.mlProgram.functions["main"]
    block = fn.block_specializations["CoreML7"]
    # A compiler can concatenate sibling projections with constant RHS
    # tensors on the first prediction. Map only those siblings in shared
    # mode, keeping single projections available for static packing.
    siblings = defaultdict(set)
    consumers = {}
    for op in block.operations:
        if mode == "shared" and op.type == "matmul" and {"x", "y"} <= set(op.inputs):
            x, y = op.inputs["x"].arguments, op.inputs["y"].arguments
            if len(x) == len(y) == 1 and x[0].name and y[0].name:
                siblings[x[0].name].add(y[0].name)
        for key, value in op.inputs.items():
            for binding in value.arguments:
                consumers.setdefault(binding.name, set()).add((op.type, key))

    shared = {v for group in siblings.values() if len(group) > 1 for v in group}
    internal = []
    offsets = {}
    # Materialize constants next to their first consumer. Lowering a
    # convolution can leave attributes such as padding and stride unused.
    pending = {}
    ordered = []
    for op in block.operations:
        if op.type == "const" and op.outputs[0].name not in block.outputs:
            pending[op.outputs[0].name] = op
            continue
        for key in sorted(op.inputs):
            for binding in op.inputs[key].arguments:
                if binding.name in pending:
                    ordered.append(pending.pop(binding.name))
        ordered.append(op)

    for op in ordered:
        if op.type == "const" and op.attributes["val"].HasField("blobFileValue"):
            tensor = op.outputs[0]
            t = tensor.type.tensorType
            dims = tuple(d.constant.size for d in t.dimensions)
            users = consumers.get(tensor.name)
            allowed = {("conv", "weight")}
            if mode == "all" or tensor.name in shared:
                allowed.add(("matmul", "y"))
            if (
                t.dataType == mil.FLOAT16
                and math.prod(dims) > 16384
                and users
                and users <= allowed
                and tensor.name not in block.outputs
            ):
                feature(stage.description.input, tensor.name, ("fp16", dims))
                fn.inputs.add().CopyFrom(tensor)
                offsets[tensor.name] = op.attributes["val"].blobFileValue.offset
                continue
        internal.append(op)
    del block.operations[:]
    block.operations.extend(internal)
    return offsets


def weight_index(blob, offsets, stage):
    """Resolve and check the Core ML blob headers before exposing any views."""
    views = {}
    length = blob.stat().st_size
    with blob.open("rb") as data:
        for arg in stage.description.input:
            if arg.name not in offsets:
                continue
            data.seek(offsets[arg.name])
            header = data.read(64)
            if len(header) != 64:
                raise ValueError("Truncated weight header")
            magic, kind, size_bytes, start = struct.unpack_from("<IIQQ", header)
            if (
                magic != 0xDEADBEEF
                or kind != 1
                or size_bytes != 2 * math.prod(arg.type.multiArrayType.shape)
                or start != data.tell()
                or start % 2
                or start + size_bytes > length
            ):
                raise ValueError("Incompatible FP16 weight header")
            views[arg.name] = start
    if views.keys() != offsets.keys():
        raise ValueError("Unbound stage weight")
    return views


def prepare_dense(graph, outer, weights, stages, mapped_weights):
    from coremltools.libmilstoragepython import _BlobStorageReader

    if __package__:
        from .palette import materialize
    else:
        from palette import materialize

    reader = _BlobStorageReader(str(weights))
    for stage in graph.pipeline.models:
        # Keep only one compiler input and one output stage in flight. This
        # also bounds the amount of temporary disk needed for large models.
        with tempfile.TemporaryDirectory(dir=stages.parent) as path:
            work = Path(path)
            (work / "weights").mkdir()
            blob = work / "weights" / "weight.bin"
            materialize(stage, reader, blob)
            weight_hash = file_digest(blob)
            digest = weight_hash
            interface = None
            index = {}
            if mapped_weights:
                # The added parameters are internal to this one stage. Keep
                # the input and output contracts of the outer pipeline.
                interface = type(stage.description)()
                interface.CopyFrom(stage.description)
                offsets = externalize(stage, mapped_weights)
                index = weight_index(blob, offsets, stage)
                if index:
                    digest = hashlib.sha256(
                        digest + json.dumps(index, sort_keys=True).encode()
                    ).digest()
            target = register(outer, stage, digest, stages, interface)
            if target.exists():
                continue
            built = compile_model(stage, work, "single")
            emitted = built / "weights" / "weight.bin"
            if emitted.exists():
                if emitted.is_symlink() or file_digest(emitted) != weight_hash:
                    raise ValueError("Compiler changed dense weight content")
            elif index:
                emitted.parent.mkdir(exist_ok=True)
                blob.rename(emitted)
            elif blob.stat().st_size > 64:
                raise ValueError("Missing dense weights")
            if index:
                (built / "external.json").write_text(json.dumps(index, sort_keys=True))
            built.rename(target)


def prepare(
    source,
    dest,
    limit,
    *,
    pointwise=False,
    dense_weights=False,
    mapped_weights=None,
    live_workspace=False,
    spatial_norm=False,
    streaming_projections=False,
    attention_matmul=False,
    query_tiles=False,
):
    from coremltools.proto import Model_pb2 as model

    if live_workspace and not pointwise:
        raise ValueError("Live workspace requires pointwise lowering")
    if mapped_weights not in (None, "filters", "shared", "all"):
        raise ValueError("Unsupported mapping mode")
    if source.suffix != ".mlmodelc" or not source.is_dir():
        raise ValueError("Expected .mlmodelc")
    data = (source / "model.mil").read_text().splitlines()
    graph = plan(
        data,
        limit,
        pointwise=pointwise,
        live_workspace=live_workspace,
        spatial_norm=spatial_norm,
        streaming_projections=streaming_projections,
        attention_matmul=attention_matmul,
        query_tiles=query_tiles,
    )
    weights = source / "weights" / "weight.bin"
    if len(graph.pipeline.models) < 2:
        meta = graph.pipeline.models[0].description.metadata.userDefined
        if not (spatial_norm or "attentionMatmuls" in meta or "queryTiles" in meta):
            raise ValueError("Graph fits a single stage. Use the original model")
        if dense_weights or mapped_weights:
            raise ValueError("Single-stage conversion requires original weights")
        # No extra pipeline, custom model or mapping for a single native graph.
        with tempfile.TemporaryDirectory(dir=dest) as folder:
            work = Path(folder)
            needs_weights = any("BLOBFILE(" in line for line in data)
            if needs_weights:
                if not weights.is_file():
                    raise ValueError("Missing weight file")
                (work / "weights").mkdir()
                shutil.copyfile(weights, work / "weights" / "weight.bin")
            built = compile_model(graph.pipeline.models[0], work, source.stem)
            emitted = built / "weights" / "weight.bin"
            if needs_weights and (
                emitted.is_symlink()
                or not emitted.is_file()
                or file_digest(emitted) != file_digest(weights)
            ):
                raise ValueError("Compiler changed the weight file")
            built.rename(dest / built.name)
        return
    if not weights.is_file():
        raise ValueError("Missing weight file")
    stages = dest / "stages"
    stages.mkdir(exist_ok=True)
    outer = model.Model(specificationVersion=8)
    outer.description.CopyFrom(graph.description)
    if dense_weights or mapped_weights:
        prepare_dense(graph, outer, weights, stages, mapped_weights)
    else:
        prepare_shared(graph, outer, weights, stages)
    compile_model(outer, dest, source.stem)


def prepare_shared(graph, outer, weights, stages):
    digest = file_digest(weights)
    # One copy per backing file. Stages share this file independent of their
    # relative positions in the graph. Avoid a link to the source directory.
    saved = stages / (digest.hex() + ".bin")
    if not saved.exists():
        shutil.copyfile(weights, saved)
    with tempfile.TemporaryDirectory(dir=stages.parent) as path:
        work = Path(path)
        (work / "weights").mkdir()
        os.link(saved, work / "weights" / "weight.bin")
        compiled = compile_model(graph, work, "program")
        for i, stage in enumerate(graph.pipeline.models):
            target = register(outer, stage, digest, stages)
            if target.exists():
                continue
            original = compiled / ("model" + str(i))
            blob = original / "weights" / "weight.bin"
            if blob.exists():
                if blob.stat().st_size != saved.stat().st_size:
                    raise ValueError("Compiler changed weight file")
                with blob.open("rb") as b:
                    if hashlib.file_digest(b, "sha256").digest() != digest:
                        raise ValueError("Compiler changed weight content")
                blob.unlink()
                blob.symlink_to(Path("../..") / saved.name)
            original.rename(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("programs", nargs="+", type=Path)
    parser.add_argument("--budget-mib", type=int, required=True)
    parser.add_argument(
        "--pointwise",
        action="store_true",
        help="lower compatible FP16 1x1 convolutions",
    )
    parser.add_argument(
        "--live-workspace",
        action="store_true",
        help="reuse pointwise workspace estimates after the last consumer in a stage",
    )
    parser.add_argument(
        "--streaming-projections",
        action="store_true",
        help="expose wide and tall matrices to bounded row and column waves",
    )
    parser.add_argument(
        "--attention-matmul",
        action="store_true",
        help="lower closed pairs of attention contractions into batch matrix products",
    )
    parser.add_argument(
        "--query-tiles",
        action="store_true",
        help="bound native FP32 attention scores by partitioning query rows",
    )
    parser.add_argument(
        "--spatial-norm",
        action="store_true",
        help="fuse closed FP32 spatial reduction chains into instance_norm",
    )
    parser.add_argument(
        "--dense-weights",
        action="store_true",
        help="materialize FP16 lookup tables once and store per-stage weights",
    )
    parser.add_argument(
        "--mapped-weights",
        choices=("filters", "shared", "all"),
        help="map FP16 filters, optionally including sibling or all right-hand "
        "matrix operands (implies --dense-weights)",
    )
    args = parser.parse_args()
    if args.live_workspace and not args.pointwise:
        parser.error("--live-workspace requires --pointwise")
    if args.streaming_projections and not (args.pointwise and args.live_workspace):
        parser.error("--streaming-projections requires --pointwise --live-workspace")
    dest = args.output.resolve()
    if dest.exists() or len({p.name for p in args.programs}) != len(args.programs):
        parser.error("Supply a new output and distinct model basenames")
    if any(dest.is_relative_to(p.resolve()) for p in args.programs):
        parser.error("Output must be outside source packages")
    with tempfile.TemporaryDirectory(dir=dest.parent) as folder:
        work = Path(folder) / "build"
        work.mkdir()
        for p in args.programs:
            prepare(
                p,
                work,
                args.budget_mib << 20,
                pointwise=args.pointwise,
                live_workspace=args.live_workspace,
                spatial_norm=args.spatial_norm,
                streaming_projections=args.streaming_projections,
                attention_matmul=args.attention_matmul,
                query_tiles=args.query_tiles,
                dense_weights=args.dense_weights,
                mapped_weights=args.mapped_weights,
            )
        work.rename(dest)


if __name__ == "__main__":
    main()
