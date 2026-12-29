# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Materialize static iOS 16-style scalar FP16 palettes once per MIL stage."""

import math
import struct


def expand(indices, table, count):
    """Read little-endian packed indices without rounding the binary16 table."""
    import numpy as np

    width = int(table.size).bit_length() - 1
    if (
        table.ndim != 1
        or table.dtype != np.uint16
        or table.size not in (2, 4, 16, 64, 256)
        or indices.ndim != 1
        or indices.dtype != np.uint8
        or count <= 0
        or indices.size != (count * width + 7) // 8
    ):
        raise ValueError("Invalid scalar palette")
    if width == 8:
        return table[indices]
    # Each group of eight entries starts on a byte boundary. Process
    # bounded runs rather than allocating one byte per bit for the tensor.
    values = np.empty(count, dtype=np.uint16)
    for start in range(0, count, 1 << 20):
        end = min(start + (1 << 20), count)
        block = indices[start * width // 8 : (end * width + 7) // 8]
        bits = np.unpackbits(block, bitorder="little")[: (end - start) * width]
        keys = np.packbits(bits.reshape(-1, width), axis=1, bitorder="little")
        values[start:end] = table[keys[:, 0]]
    return values


def materialize(stage, reader, path):
    """Repack every file reference. No stage maps another stage's constants."""
    from coremltools.libmilstoragepython import _BlobStorageWriter
    from coremltools.proto import MIL_pb2 as mil

    def shape(value, kind):
        t = value.type.tensorType
        dims = tuple(d.constant.size for d in t.dimensions)
        if t.dataType != kind or t.rank != len(dims) or any(d <= 0 for d in dims):
            raise ValueError("Expected a static tensor")
        return dims

    def read(value, kind):
        dims = shape(value, kind)
        blob = value.blobFileValue
        if blob.fileName != "@model_path/weights/weight.bin":
            raise ValueError("Expected file-backed palette parameters")
        get = reader.read_uint8_data if kind == mil.UINT8 else reader.read_fp16_data
        data = get(blob.offset)
        if data.size != math.prod(dims):
            raise ValueError("Unexpected constant size")
        return data

    writer = _BlobStorageWriter(str(path))
    block = stage.mlProgram.functions["main"].block_specializations["CoreML7"]
    for op in block.operations:
        fields = op.attributes
        if op.type == "constexpr_lut_to_dense":
            if (
                set(fields) != {"indices", "lut", "shape", "name"}
                or len(op.outputs) != 1
            ):
                raise ValueError("Unsupported palette operation")
            dims = shape(op.outputs[0], mil.FLOAT16)
            if (
                len(shape(fields["indices"], mil.UINT8)) != 1
                or len(shape(fields["lut"], mil.FLOAT16)) != 1
                or shape(fields["shape"], mil.UINT32) != (len(dims),)
                or fields["shape"].immediateValue.tensor.bytes.values
                != struct.pack(f"<{len(dims)}I", *dims)
            ):
                raise ValueError("Inconsistent palette shape")
            data = expand(
                read(fields["indices"], mil.UINT8),
                read(fields["lut"], mil.FLOAT16),
                math.prod(dims),
            )
            op.type = "const"
            for name in ("shape", "lut", "indices"):
                del fields[name]
            value = fields["val"]
            value.type.CopyFrom(op.outputs[0].type)
            value.blobFileValue.fileName = "@model_path/weights/weight.bin"
        elif (
            op.type == "const"
            and "val" in fields
            and fields["val"].HasField("blobFileValue")
        ):
            value = fields["val"]
            data = read(value, mil.FLOAT16)
        elif any(v.HasField("blobFileValue") for v in fields.values()):
            raise ValueError("Unsupported file-backed operation")
        else:
            continue
        value.blobFileValue.offset = writer.write_fp16_data(data)
    del writer
