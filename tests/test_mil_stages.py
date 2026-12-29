# SPDX-License-Identifier: BSD-2-Clause-Patent
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools.EldenMetalNPU.runtime.mil_stages import boundaries, parse, plan, scan


class StagePlanner(unittest.TestCase):
    def test_multiple_outputs_and_fan_in(self):
        op, outs, args, _ = parse(
            "tensor<fp16, [9]> a, tensor<fp16, [9]> b = split(x = x, sizes = s)"
            '[name = tensor<string, []>("split")];'
        )
        self.assertEqual((op, sorted(outs), args["x"]), ("split", ["a", "b"], ["x"]))
        _, _, refs, _ = parse(
            "tensor<fp32, [1, 18]> y = concat(values = (a, b), axis = h)"
            '[name = tensor<string, []>("concat")];'
        )
        self.assertEqual(refs, {"values": ["a", "b"], "axis": ["h"]})

    def test_no_partial_parse(self):
        for signature in (
            "tensor<fp32, [1, ?]> x",
            "tensor<bool, [0]> a",
            "tensor<fp16, [1]> a, tensor<fp16, [2]> a",
        ):
            with self.assertRaises(ValueError):
                scan(signature)
        with self.assertRaises(ValueError):
            parse("tensor<fp16, []> x = add(x = a, x = b)[];")
        with self.assertRaises(ValueError):
            plan([], 64)

    def test_branch_lifetimes_and_repeated_weight(self):
        weights = {"v": ("fp16", (40,)), "w": ("fp16", (40,))}
        types = dict(
            weights,
            wide=("fp32", (1024,)),
            narrow=("fp16", (1,)),
            right=("fp16", (1,)),
            result=("fp16", (1,)),
        )
        last = {"wide": 1, "narrow": 3, "right": 3, "result": 4}

        def node(name, *inputs):
            return "op", {name: types[name]}, {"x": list(inputs)}, ""

        ops = [
            node("wide", "v"),
            node("narrow", "v", "wide"),
            node("right", "w"),
            node("result", "narrow", "right"),
        ]
        self.assertEqual(boundaries(ops, weights, types, last, 100), [0, 2, 4])
        self.assertEqual(boundaries(ops, weights, types, last, 240), [0, 4])


class PointwiseLowering(unittest.TestCase):
    def setUp(self):
        self.types = {
            "x": ("fp16", (2, 320, 16, 20)),
            "w": ("fp16", (384, 320, 1, 1)),
            "b": ("fp16", (384,)),
            "y": ("fp16", (2, 384, 16, 20)),
        }
        self.refs = {"x": ["x"], "weight": ["w"], "bias": ["b"]}

    def node(self, name="y"):
        return ("conv", {name: self.types[name]}, self.refs, "")

    def lower(self, *ops):
        from tools.EldenMetalNPU.runtime.mil_stages import attr
        from tools.EldenMetalNPU.runtime.pointwise import lower

        return lower(ops, self.types, attr)

    def test_single_product_bias_activation_and_output_names(self):
        self.types["projection_0"] = self.types["y"]
        relu = ("relu", {"z": self.types["y"]}, {"x": ["y"]}, "")
        ops = self.lower(self.node(), relu)
        outputs = [
            t for op, out, _, _ in ops if op == "matmul" for _, t in out.values()
        ]
        self.assertEqual(outputs, [(640, 384)])
        nonconst = [item for item in ops if item[0] != "const"]
        self.assertEqual(
            [op[0] for op in nonconst[-5:]],
            ["matmul", "add", "reshape", "transpose", "relu"],
        )
        self.assertEqual(nonconst[-2][1], {"y": self.types["y"]})
        self.assertEqual(nonconst[-1], relu)
        names = [name for _, out, _, _ in ops for name in out]
        self.assertEqual(len(names), len(set(names)))
        self.assertNotIn("projection_0", names)

    def test_reuse_sibling_input_and_fold_nhwc(self):
        self.types.update(
            y2=self.types["y"], source=("fp16", (2, 16, 20, 320)), perm=("int32", (4,))
        )
        const = (
            "const",
            {"perm": self.types["perm"]},
            {},
            "val = tensor<int32, [4]>([0, 3, 1, 2])",
        )
        trans = (
            "transpose",
            {"x": self.types["x"]},
            {"perm": ["perm"], "x": ["source"]},
            "",
        )
        ops = self.lower(const, trans, self.node(), self.node("y2"))
        self.assertEqual(sum(op[0] == "split" for op in ops), 0)
        self.assertEqual(sum(op[0] == "transpose" for op in ops), 3)
        first = next(op for op in ops if op[0] == "reshape")
        self.assertEqual(first[2]["x"], ["source"])
        self.assertEqual(sum(op[0] == "matmul" for op in ops), 2)

    def test_unsupported_partial_row_group_stays_conv(self):
        self.types.update(
            x=("fp16", (2, 320, 17, 19)),
            y=("fp16", (2, 384, 17, 19)),
        )
        self.assertEqual(self.lower(self.node()), [self.node()])

    def test_too_many_packets_and_oversized_spatial_maps(self):
        self.types.update(
            x=("fp16", (1, 1280, 16, 16)),
            w=("fp16", (4400, 1280, 1, 1)),
            y=("fp16", (1, 4400, 16, 16)),
        )
        del self.refs["bias"]
        self.assertEqual(self.lower(self.node()), [self.node()])
        self.types.update(
            x=("fp16", (1, 320, 100, 100)),
            w=("fp16", (640, 320, 1, 1)),
            y=("fp16", (1, 640, 100, 100)),
        )
        self.assertEqual(self.lower(self.node()), [self.node()])

    def test_unsupported_stays_conv(self):
        from tools.EldenMetalNPU.runtime.pointwise import projection

        for name, ty in [
            ("x", ("fp32", (2, 320, 16, 20))),
            ("w", ("fp16", (384, 160, 1, 1))),
            ("w", ("fp16", (384, 320, 3, 3))),
            ("b", ("fp16", (383,))),
            ("y", ("fp16", (2, 384, 17, 18))),
        ]:
            with self.subTest(name=name, ty=ty):
                modified = {**self.types, name: ty}
                self.assertIsNone(projection(self.refs, modified["y"], modified, {}))
        for key, value in [
            ("groups", 2),
            ("groups", 320),
            ("strides", [1, 2]),
            ("pad_type", "custom"),
            ("pad", [0, 1, 0, 0]),
            ("dilations", [2, 2]),
            ("unknown", 1),
            ("pad_type", "invalid"),
            ("groups", None),
        ]:
            with self.subTest(key=key, value=value):
                types = {**self.types, "p": ("int32", ())}
                refs = {**self.refs, key: ["p"]}
                self.assertIsNone(projection(refs, types["y"], types, {"p": value}))

    def test_palette_descriptor_requires_exclusive_use(self):
        fields = 'name = tensor<string, []>("w"), shape = tensor<uint32, [4]>([384, 320, 1, 1])'
        lut = ("constexpr_lut_to_dense", {"w": self.types["w"]}, {}, fields)
        conv = self.node()
        lowered = self.lower(lut, conv)
        self.assertEqual(lowered[0][1]["w"], ("fp16", (384, 320)))
        self.assertTrue(lowered[0][3].endswith("tensor<uint32, [2]>([384, 320])"))
        self.assertEqual(next(op[2]["y"] for op in lowered if op[0] == "matmul"), ["w"])
        reader = ("identity", {"borrowed": self.types["w"]}, {"x": ["w"]}, "")
        shared = self.lower(lut, conv, reader)
        self.assertEqual(shared[0], lut)
        self.assertEqual(shared[-1], reader)
        self.assertNotEqual(
            next(op[2]["y"] for op in shared if op[0] == "matmul"), ["w"]
        )

    def test_stage_workspace_and_low_intensity_guard(self):
        from tools.EldenMetalNPU.runtime.mil_stages import attr
        from tools.EldenMetalNPU.runtime.pointwise import lower

        self.types["y2"] = self.types["y"]
        a, b = self.node(), self.node("y2")
        budget = 2 * 640 * (320 + 384)
        ops = lower([a, b], self.types, attr, workspace=budget)
        self.assertEqual(ops[-1], b)
        self.assertEqual(sum(op[0] == "matmul" for op in ops), 1)
        ops = lower([a, b], self.types, attr, workspace=budget + 2 * 640 * 384)
        self.assertEqual(sum(op[0] == "matmul" for op in ops), 2)
        self.types.update(x=("fp16", (1, 320, 10, 30)), y=("fp16", (1, 384, 10, 30)))
        self.assertEqual(self.lower(self.node()), [self.node()])

    def test_workspace_reuse_waits_for_every_alias_and_export(self):
        from tools.EldenMetalNPU.runtime.mil_stages import attr
        from tools.EldenMetalNPU.runtime.pointwise import lower

        self.types.update(y2=self.types["y"], alias=self.types["y"], z=self.types["y"])
        a, b = self.node(), self.node("y2")
        view = ("reshape", {"alias": self.types["alias"]}, {"x": ["y"]}, "")
        use = (
            "add",
            {"z": self.types["z"]},
            {"x": ["alias"], "y": ["alias"]},
            "",
        )
        budget = 2 * 640 * (320 + 384)

        def count(graph, exports):
            ops = lower(graph, self.types, attr, workspace=budget, exports=exports)
            return sum(item[0] == "matmul" for item in ops)

        self.assertEqual(count([a, view, use, b], {"z", "y2"}), 2)
        self.assertEqual(count([a, view, b, use], {"z", "y2"}), 1)
        self.assertEqual(count([a, view, use, b], {"alias", "z", "y2"}), 1)
        self.assertEqual(count([a, view, use, b], {"y", "z", "y2"}), 1)
        self.assertEqual(count([a, view, use, b], None), 1)

    def test_workspace_keeps_shared_input_until_its_last_reader(self):
        from tools.EldenMetalNPU.runtime.mil_stages import attr
        from tools.EldenMetalNPU.runtime.pointwise import lower

        self.types.update(x2=self.types["x"], y2=self.types["y"], y3=self.types["y"])
        a, b, c = self.node(), self.node("y2"), self.node("y3")
        b = (b[0], b[1], {**b[2], "x": ["x2"]}, b[3])
        use = ("add", {"z": self.types["y"]}, {"x": ["y"], "y": ["y"]}, "")
        budget = 2 * 640 * (320 + 384)
        ops = lower(
            [a, use, b, c],
            self.types,
            attr,
            workspace=budget,
            exports={"y2", "y3", "z"},
        )
        self.assertIn(b, ops)
        matrices = [op[2]["x"] for op in ops if op[0] == "matmul"]
        self.assertEqual(len(matrices), 2)
        self.assertEqual(matrices[0], matrices[1])
        ops = lower(
            [a, use, b], self.types, attr, workspace=budget, exports={"y2", "z"}
        )
        self.assertEqual(sum(op[0] == "matmul" for op in ops), 2)

    def test_streaming_keeps_one_matrix_and_weight_view(self):
        from tools.EldenMetalNPU.runtime.mil_stages import attr
        from tools.EldenMetalNPU.runtime.pointwise import lower

        for rows, channels, features in (
            (576, 1792, 6208),
            (512, 4576, 768),
            (3104, 512, 384),
        ):
            with self.subTest(shape=(rows, channels, features)):
                self.types.update(
                    x=("fp16", (2, channels, rows // 2, 1)),
                    w=("fp16", (features, channels, 1, 1)),
                    b=("fp16", (features,)),
                    y=("fp16", (2, features, rows // 2, 1)),
                )
                graph = [self.node()]
                self.assertEqual(lower(graph, self.types, attr), graph)
                size = 2 * rows * (channels + features)

                def run(budget, graph=graph):
                    return lower(
                        graph,
                        self.types,
                        attr,
                        exports={"y"},
                        streaming=True,
                        workspace=budget,
                    )

                self.assertEqual(run(size - 1), graph)
                output = run(size)
                self.assertEqual(
                    [t for t, *_ in output if t != "const"],
                    [
                        "transpose",
                        "reshape",
                        "reshape",
                        "matmul",
                        "add",
                        "reshape",
                        "transpose",
                    ],
                )
                self.assertEqual(output[-1][1], {"y": self.types["y"]})
                self.assertEqual(
                    sum(args.get("x") == ["w"] for _, _, args, _ in output), 1
                )

    def test_streaming_rejects_invalid_or_excessive_work(self):
        from tools.EldenMetalNPU.runtime.pointwise import fits_grid

        for rows, cols, depth in [
            (480, 8192, 512),
            (513, 5120, 1024),
            (1024, 4097, 512),
            (512, 16384, 16416),  # 272 panels per band
            (1048576, 2048, 1024),  # output exceeds the descriptor
        ]:
            self.assertFalse(fits_grid(rows, cols, depth, True))
        self.assertTrue(fits_grid(32768, 1024, 4096, True))
        self.assertTrue(fits_grid(32768, 1024, 4128, True))  # GPU retains a prefix
        with self.assertRaisesRegex(ValueError, "live workspace"):
            plan([], 1024, pointwise=True, streaming_projections=True)


class AttentionLowering(unittest.TestCase):
    def setUp(self):
        self.types = {
            "k": ("fp16", (3, 11, 1, 4)),
            "q": ("fp16", (3, 4, 1, 17)),
            "v": ("fp16", (3, 7, 1, 11)),
            "scale": ("fp16", ()),
            "axis": ("int32", ()),
            "e": ("string", ()),
            "f": ("string", ()),
            "attention_0": ("fp16", ()),
        }
        self.types.update(dict.fromkeys(["s", "t", "p"], ("fp16", (3, 11, 1, 17))))
        self.types["z"] = ("fp16", (3, 7, 1, 17))

        def node(tag, name, **args):
            return tag, {name: self.types[name]}, args, ""

        def const(name, val):
            return (
                "const",
                {name: self.types[name]},
                {},
                f"val = tensor<{self.types[name][0]}, []>({val})",
            )

        self.graph = [
            const("e", '"axhc,achy->axhy"'),
            const("f", '"avhx,axhy->avhy"'),
            const("axis", "-3"),
            node("einsum", "s", values=["k", "q"], equation=["e"]),
            node("mul", "t", x=["s"], y=["scale"]),
            node("softmax", "p", x=["t"], axis=["axis"]),
            node("einsum", "z", values=["v", "p"], equation=["f"]),
        ]

    def convert(self, graph=None, exports=("z",)):
        from tools.EldenMetalNPU.runtime.attention import lower
        from tools.EldenMetalNPU.runtime.mil_stages import attr

        return lower(self.graph if graph is None else graph, self.types, attr, exports)

    def test_retain_unknown_or_escaping_chain(self):
        for escaped in ("s", "t", "p"):
            self.assertEqual(self.convert(exports={"z", escaped}), (self.graph, 0))
        for index, token, replacement in [
            (0, "axhc", "axhh"),
            (1, "avhy", "ayhv"),
            (2, "-3", "-1"),
        ]:
            item = self.graph[index]
            graph = self.graph.copy()
            graph[index] = (*item[:3], item[3].replace(token, replacement))
            self.assertEqual(self.convert(graph), (graph, 0))
        for extra in [
            ("identity", {"other": self.types["s"]}, {"x": ["s"]}, ""),
            ("custom", {"other": self.types["k"]}, {"x": ["k"]}, ""),
        ]:
            graph = self.graph[:-1] + [extra, self.graph[-1]]
            self.assertEqual(self.convert(graph), (graph, 0))
        for key, bad in [
            ("scale", ("fp16", (1,))),
            ("q", ("fp16", (3, 4, 2, 17))),
            ("v", ("fp16", (1, 7, 1, 11))),
            ("k", ("fp32", (3, 11, 1, 4))),
        ]:
            prev = self.types[key]
            self.types[key] = bad
            self.assertEqual(self.convert(), (self.graph, 0))
            self.types[key] = prev

    def test_head_local_order_and_input_lifetime(self):
        # Two heads share key/query inputs while consuming different scores.
        def sibling(item):
            tag, out, refs, attrs = item
            old = next(iter(out))
            self.types[old + "2"] = self.types[old]
            return (
                tag,
                {old + "2": self.types[old]},
                {
                    k: [a + "2" if a in ("s", "t", "p") else a for a in group]
                    for k, group in refs.items()
                },
                attrs,
            )

        graph = self.graph[:3] + [
            q for item in self.graph[3:] for q in (item, sibling(item))
        ]
        result, n = self.convert(graph, {"z", "z2"})
        self.assertEqual(n, 2)
        ops = [op for op, *_ in result if op not in ("const", "reshape")]
        self.assertEqual(ops, ["matmul", "mul", "softmax", "matmul"] * 2)
        self.assertEqual(
            [next(iter(out)) for _, out, _, _ in result if "z" in out or "z2" in out],
            ["z", "z2"],
        )
        self.assertNotIn(
            "attention_0", {key for _, outputs, _, _ in result for key in outputs}
        )

    def test_batched_scores_match_einsum(self):
        import json

        try:
            import numpy as np
        except ImportError:
            self.skipTest("NumPy is optional outside the Core ML preparation tools")
        rng = np.random.default_rng(0)
        data = {
            name: rng.standard_normal(self.types[name][1]).astype(np.float32)
            for name in ("k", "q", "v")
        }
        data["scale"] = 0.125

        def softmax(a, axis):
            s = np.exp(a - a.max(axis, keepdims=True))
            return s / s.sum(axis, keepdims=True)

        s = np.einsum("axhc,achy->axhy", data["k"], data["q"])
        expected = np.einsum(
            "avhx,axhy->avhy", data["v"], softmax(s * data["scale"], 1)
        )
        result, n = self.convert()
        self.assertEqual(n, 1)
        for op, outs, refs, attrs in result:
            name = next(iter(outs))
            args = {k: data[v[0]] for k, v in refs.items()}
            if op == "const":
                data[name] = json.loads(attrs.rsplit(">(", 1)[1][:-1])
                continue
            if op == "reshape":
                y = args["x"].reshape(args["shape"])
            elif op == "matmul":
                self.assertFalse(args["transpose_x"] or args["transpose_y"])
                y = args["x"] @ args["y"]
            elif op == "mul":
                y = args["x"] * args["y"]
            elif op == "softmax":
                y = softmax(args["x"], args["axis"])
            else:
                self.fail(op)
            self.assertEqual(y.shape, outs[name][1])
            data[name] = y
        np.testing.assert_allclose(data["z"], expected, rtol=1e-5, atol=1e-6)


class QueryTiles(unittest.TestCase):
    def setUp(self):
        self.types = {
            "q": ("fp32", (2, 3, 17, 3)),
            "k": ("fp32", (2, 3, 53, 3)),
            "v": ("fp32", (2, 3, 53, 4)),
            "c": ("fp32", (2, 3, 17, 4)),
            "s": ("fp32", (2, 3, 17, 53)),
            "p": ("fp32", (2, 3, 17, 53)),
        }

        def op(tag, out, **refs):
            return tag, {out: self.types[out]}, {k: [v] for k, v in refs.items()}, ""

        def const(key, kind, val):
            self.types[key] = (kind, ())
            return (
                "const",
                {key: self.types[key]},
                {},
                f"val = tensor<{kind}, []>({val})",
            )

        self.graph = [
            const("off", "bool", "false"),
            const("on", "bool", "true"),
            const("last", "int32", "-1"),
            op("matmul", "s", x="q", y="k", transpose_x="off", transpose_y="on"),
            op("softmax", "p", x="s", axis="last"),
            op("matmul", "c", x="p", y="v", transpose_x="off", transpose_y="off"),
        ]
        self.row = 2 * 3 * 53 * 4

    def convert(self, rows=5, outputs=("c",)):
        from tools.EldenMetalNPU.runtime.attention import lower
        from tools.EldenMetalNPU.runtime.mil_stages import attr

        return lower(self.graph, self.types, attr, outputs, query_bytes=rows * self.row)

    def test_complete_softmax_rows_partial_tail_and_shared_operands(self):
        import json

        graph, changed = self.convert()
        self.assertEqual(changed, 1)
        literals = {
            next(iter(out)): json.loads(fields.rsplit(">(", 1)[1][:-1])
            for op, out, _, fields in graph
            if op == "const"
        }
        slices = [refs for op, _, refs, _ in graph if op == "slice_by_size"]
        self.assertEqual([literals[x["begin"][0]][-2] for x in slices], [0, 5, 10, 15])
        self.assertEqual([literals[x["size"][0]][-2] for x in slices], [5, 5, 5, 2])
        self.assertEqual(
            [next(iter(out.values())) for op, out, _, _ in graph if op == "softmax"],
            [("fp32", (2, 3, r, 53)) for r in (5, 5, 5, 2)],
        )
        self.assertEqual(
            [args["y"][0] for op, _, args, _ in graph if op == "matmul"], ["k", "v"] * 4
        )
        self.assertEqual(graph[-1][:2], ("concat", {"c": self.types["c"]}))
        self.assertEqual(literals[graph[-1][2]["axis"][0]], 2)

    def test_no_split_for_masked_escaping_or_excessive_work(self):
        for rows in (1, 17):
            self.assertEqual(self.convert(rows), (self.graph, 0))
        for name in ("s", "p"):
            self.assertEqual(self.convert(outputs=("c", name)), (self.graph, 0))
        self.graph[4][2]["x"] = ["masked"]
        self.types["masked"] = self.types["s"]
        self.graph.insert(
            4, ("add", {"masked": self.types["s"]}, {"x": ["s"], "y": ["mask"]}, "")
        )
        self.assertEqual(self.convert(), (self.graph, 0))

    def test_preserve_fp16_native_reduction(self):
        for name, (dtype, dims) in self.types.items():
            if dtype == "fp32":
                self.types[name] = ("fp16", dims)
        for _, outputs, _, _ in self.graph:
            outputs.update({name: self.types[name] for name in outputs})
        self.assertEqual(self.convert(), (self.graph, 0))

    def test_preserve_unknown_transposes_and_reduction_axes(self):
        self.graph[3][2]["transpose_x"] = ["off_unknown"]
        self.assertEqual(self.convert(), (self.graph, 0))
        self.graph[3][2]["transpose_x"] = ["off"]
        self.graph[2] = (*self.graph[2][:3], "val = tensor<int32, []>(2)")
        self.assertEqual(self.convert(), (self.graph, 0))


class PaletteMaterialization(unittest.TestCase):
    def setUp(self):
        try:
            import numpy as np
        except ImportError:
            self.skipTest("NumPy is optional outside the Core ML preparation tools")
        self.np = np

    def test_scalar_palette_bytes_match_independent_bit_stream(self):
        from tools.EldenMetalNPU.runtime.palette import expand

        np = self.np
        for width in (1, 2, 4, 6, 8):
            with self.subTest(width=width):
                # Include sign bits, subnormals and NaN payloads. A round
                # trip through Python float would lose some payloads.
                table = np.arange(1 << width, dtype=np.uint16) * 193 + 0x7C01
                table[0] = 0x8000
                keys = [i * 13 % len(table) for i in range(259)]
                bits = sum(key << (width * i) for i, key in enumerate(keys))
                size = (len(keys) * width + 7) // 8
                packed = np.frombuffer(bits.to_bytes(size, "little"), dtype=np.uint8)
                self.assertEqual(
                    expand(packed, table, len(keys)).tobytes(), table[keys].tobytes()
                )

    def test_block_boundary_with_partial_last_byte(self):
        from tools.EldenMetalNPU.runtime.palette import expand

        np = self.np
        table = np.arange(64, dtype=np.uint16)
        # [1, 2, 3, 4] packed independently in three little-endian bytes.
        data = np.tile(np.array([0x81, 0x30, 0x10], np.uint8), (1 << 18) + 1)
        result = expand(data, table, (1 << 20) + 3)
        self.assertEqual(result[-7:].tolist(), [1, 2, 3, 4, 1, 2, 3])

    def test_reject_malformed_palette(self):
        from tools.EldenMetalNPU.runtime.palette import expand

        np = self.np
        for n, count, length in [(8, 2, 1), (64, 6, 4), (4, 0, 0), (256, 1, 2)]:
            with (
                self.subTest(n=n, count=count, length=length),
                self.assertRaises(ValueError),
            ):
                expand(np.zeros(length, np.uint8), np.zeros(n, np.uint16), count)


class WeightViews(unittest.TestCase):
    def test_blob_header_and_extent(self):
        import struct
        from tempfile import TemporaryDirectory
        from types import SimpleNamespace as Record

        from tools.EldenMetalNPU.runtime.mil_stages import weight_index

        ty = Record(multiArrayType=Record(shape=(2, 3)))
        stage = Record(description=Record(input=[Record(name="a", type=ty)]))
        with TemporaryDirectory() as folder:
            blob = Path(folder) / "weight.bin"
            header = struct.pack("<IIQQ", 0xDEADBEEF, 1, 12, 128)
            data = bytes(64) + header.ljust(64, b"\0") + bytes(12)
            blob.write_bytes(data)
            self.assertEqual(weight_index(blob, {"a": 64}, stage), {"a": 128})
            for offsets in ({"a": 65}, {"a": 100}, {"b": 64}):
                with self.assertRaises(ValueError):
                    weight_index(blob, offsets, stage)
            for modified in (
                data[:-1],
                data[:64] + bytes(24) + data[88:],
                data[:80] + struct.pack("<Q", 132) + data[88:],
            ):
                blob.write_bytes(modified)
                with self.assertRaises(ValueError):
                    weight_index(blob, {"a": 64}, stage)

    def test_only_exclusive_conv_operands_are_lifted(self):
        try:
            from coremltools.proto import Model_pb2
        except ImportError:
            self.skipTest("Core ML conversion dependency")
        from tools.EldenMetalNPU.runtime.mil_stages import externalize, varout

        stage = Model_pb2.Model(specificationVersion=8)
        fn = stage.mlProgram.functions["main"]
        block = fn.block_specializations["CoreML7"]
        for i, name in enumerate(("kernel", "projection", "shared", "unused")):
            op = block.operations.add(type="const")
            varout(op.outputs.add(), name, ("fp16", (160, 160, 1, 1)))
            op.attributes["val"].blobFileValue.offset = 64 * (i + 1)
        for name, kind, binding in (
            ("kernel", "conv", "weight"),
            ("projection", "matmul", "y"),
            ("shared", "conv", "weight"),
            ("shared", "identity", "x"),
        ):
            op = block.operations.add(type=kind)
            op.inputs[binding].arguments.add().name = name
        both = Model_pb2.Model()
        both.CopyFrom(stage)
        self.assertEqual(externalize(both, "all"), {"kernel": 64, "projection": 128})
        self.assertEqual(externalize(stage), {"kernel": 64})
        self.assertEqual([v.name for v in fn.inputs], ["kernel"])
        self.assertEqual(
            [o.outputs[0].name for o in block.operations if o.type == "const"],
            ["projection", "shared"],
        )

    def test_shared_projection_requires_distinct_siblings(self):
        try:
            from coremltools.proto import Model_pb2
        except ImportError:
            self.skipTest("Core ML conversion dependency")
        from tools.EldenMetalNPU.runtime.mil_stages import externalize, varout

        stage = Model_pb2.Model(specificationVersion=8)
        block = stage.mlProgram.functions["main"].block_specializations["CoreML7"]
        for i, name in enumerate(("a", "b", "c", "d")):
            op = block.operations.add(type="const")
            varout(op.outputs.add(), name, ("fp16", (160, 160)))
            op.attributes["val"].blobFileValue.offset = 64 * (i + 1)
        for x, y in (("p", "a"), ("p", "b"), ("q", "c"), ("q", "c"), ("r", "d")):
            op = block.operations.add(type="matmul")
            op.inputs["x"].arguments.add().name = x
            op.inputs["y"].arguments.add().name = y
        self.assertEqual(externalize(stage, "shared"), {"a": 64, "b": 128})


class SpatialNormalization(unittest.TestCase):
    def setUp(self):
        self.shape = (3, 7, 5, 9, 13)
        dtype = ("fp32", self.shape)
        self.types = dict.fromkeys(
            ["input", "delta", "squared", "out", "spatial_norm_0"], dtype
        )
        self.types.update(
            dict.fromkeys(
                ["avg", "variance", "regularized", "std"], ("fp32", (3, 7, 1, 1, 1))
            )
        )
        self.constants = {}
        self.literal("axes", "int32, [3]", "[2, 3, 4]")
        self.literal("keep", "bool, []", "true")
        self.literal("epsilon", "fp32, []", "0x1.0c6f7ap-20")

        def op(tag, out, **inputs):
            return tag, {out: self.types[out]}, {k: [v] for k, v in inputs.items()}, out

        self.ops = [
            op("reduce_mean", "avg", x="input", axes="axes", keep_dims="keep"),
            op("sub", "delta", x="input", y="avg"),
            op("square", "squared", x="delta"),
            op("reduce_mean", "variance", x="squared", axes="axes", keep_dims="keep"),
            op("add", "regularized", x="variance", y="epsilon"),
            op("sqrt", "std", x="regularized"),
            op("real_div", "out", x="delta", y="std"),
        ]

    def literal(self, name, ty, value):
        constant = parse(f"tensor<{ty}> {name} = const()[val = tensor<{ty}>({value})];")
        self.types.update(constant[1])
        self.constants[name] = constant

    def converted(self, *extra):
        from tools.EldenMetalNPU.runtime.mil_stages import attr
        from tools.EldenMetalNPU.runtime.spatial_norm import fuse

        return list(fuse(self.ops, self.constants, self.types, ["out", *extra], attr))

    def test_reshape_preserves_groups_epsilon_and_output(self):
        pre, norm, post = self.converted()
        self.assertEqual(
            [pre[0], norm[0], post[0]], ["reshape", "instance_norm", "reshape"]
        )
        self.assertEqual(pre[2]["x"], ["input"])
        self.assertNotIn("spatial_norm_0", pre[1])
        self.assertEqual(list(pre[1].values()), [("fp32", (3, 7, 45, 13))])
        self.assertEqual(norm[2], {"x": list(pre[1]), "epsilon": ["epsilon"]})
        self.assertEqual(post[2]["x"], list(norm[1]))
        self.assertEqual(post[1], self.ops[-1][1])
        self.assertIn(str(list(self.shape)), self.constants[post[2]["shape"][0]][3])

    def test_external_consumers_and_exports_block_fusion(self):
        for name in ("avg", "delta", "squared", "variance", "regularized", "std"):
            self.assertEqual(self.converted(name), self.ops)
        self.ops.append(
            ("square", {"extra": self.types["delta"]}, {"x": ["delta"]}, "")
        )
        self.assertEqual(self.converted(), self.ops)
        self.assertEqual(len(self.constants), 3)

    def test_incompatible_statistics_are_untouched(self):
        self.literal("axes", "int32, [3]", "[1, 2, 3]")
        self.assertEqual(self.converted(), self.ops)
        self.literal("axes", "int32, [3]", "[2, 3, 4]")
        self.literal("keep", "bool, []", "false")
        self.assertEqual(self.converted(), self.ops)
        self.literal("keep", "bool, []", "true")
        self.literal("epsilon", "fp32, []", "0x0p+0")
        self.assertEqual(self.converted(), self.ops)
        self.literal("epsilon", "fp32, []", "0x1p-12")
        self.ops[-1][2]["x"] = ["input"]
        self.assertEqual(self.converted(), self.ops)

    def test_unsupported_precision_and_broadcast(self):
        self.types["input"] = ("fp16", self.shape)
        self.assertEqual(self.converted(), self.ops)
        self.types["input"] = ("fp32", self.shape)
        self.types["variance"] = ("fp32", (3, 1, 1, 1, 1))
        self.assertEqual(self.converted(), self.ops)
