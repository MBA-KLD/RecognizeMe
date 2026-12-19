#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Rebuild a compiled Core ML ML Program (`.mlmodelc`) for the macOS 13 opset.

The bundled models were exported with `minimum_deployment_target=macOS15` (spec 9, `ios18`
opset), so Core ML on macOS 13 Ventura refuses to load them. Every op they use also exists in
the `ios16` opset with identical parameters, so this tool reads the compiled `model.mil` text
plus its `weights/weight.bin`, rebuilds the exact same graph op-by-op with coremltools at
`iOS16`/`macOS13`, and saves a spec-7 `.mlpackage`. Weights are copied bit-for-bit.

Usage:
  python3 mil_to_macos13.py <compiled.mlmodelc> <output.mlpackage>
"""

from __future__ import annotations

import json
import re
import struct
import sys
from pathlib import Path

import numpy as np
import coremltools as ct
from coremltools.converters.mil.mil import Builder as mb
from coremltools.converters.mil.mil import Function, Placeholder, Program, types

NP_DTYPES = {
    "fp16": np.float16,
    "fp32": np.float32,
    "fp64": np.float64,
    "int8": np.int8,
    "uint8": np.uint8,
    "int16": np.int16,
    "uint16": np.uint16,
    "int32": np.int32,
    "int64": np.int64,
    "bool": np.bool_,
}
MIL_TYPES = {
    "fp16": types.fp16,
    "fp32": types.fp32,
    "int32": types.int32,
    "bool": types.bool,
}

BLOB_SENTINEL = 0xDEADBEEF


# ---------------------------------------------------------------------------------------------
# Tokenizer / literal parser for the MIL text format emitted by coremlcompiler.
# ---------------------------------------------------------------------------------------------

class Cursor:
    def __init__(self, text: str):
        self.text = text
        self.pos = 0

    def ws(self):
        while self.pos < len(self.text) and self.text[self.pos] in " \t\r\n":
            self.pos += 1

    def peek(self, s: str) -> bool:
        self.ws()
        return self.text.startswith(s, self.pos)

    def expect(self, s: str):
        self.ws()
        if not self.text.startswith(s, self.pos):
            raise ValueError(f"expected {s!r} at: {self.text[self.pos:self.pos + 80]!r}")
        self.pos += len(s)

    def ident(self) -> str:
        self.ws()
        m = re.compile(r"[A-Za-z_][A-Za-z0-9_]*").match(self.text, self.pos)
        if not m:
            raise ValueError(f"expected identifier at: {self.text[self.pos:self.pos + 80]!r}")
        self.pos = m.end()
        return m.group(0)

    def until_balanced(self, open_ch: str, close_ch: str) -> str:
        """Return text inside a balanced bracket starting at the current open char."""
        self.expect(open_ch)
        depth, start, in_str = 1, self.pos, False
        while depth:
            c = self.text[self.pos]
            if in_str:
                if c == "\\":
                    self.pos += 1
                elif c == '"':
                    in_str = False
            elif c == '"':
                in_str = True
            elif c == open_ch:
                depth += 1
            elif c == close_ch:
                depth -= 1
            self.pos += 1
        return self.text[start:self.pos - 1]


def parse_type(cur: Cursor):
    """Returns (dtype_name, shape or None for scalars)."""
    name = cur.ident()
    if name != "tensor":
        return name, None
    cur.expect("<")
    dtype = cur.ident()
    cur.expect(",")
    cur.expect("[")
    dims = []
    while not cur.peek("]"):
        cur.ws()
        m = re.compile(r"-?\d+").match(cur.text, cur.pos)
        if not m:
            raise ValueError(f"unsupported dimension at: {cur.text[cur.pos:cur.pos + 40]!r}")
        dims.append(int(m.group(0)))
        cur.pos = m.end()
        if cur.peek(","):
            cur.expect(",")
    cur.expect("]")
    cur.expect(">")
    return dtype, dims


def parse_scalar_token(tok: str, dtype: str):
    tok = tok.strip()
    if dtype == "bool":
        return tok == "true"
    if dtype == "string":
        return json.loads(tok)
    if dtype.startswith("fp"):
        low = tok.lower()
        if low in ("inf", "+inf"):
            return float("inf")
        if low == "-inf":
            return float("-inf")
        if low == "nan":
            return float("nan")
        return float.fromhex(tok) if "0x" in low else float(tok)
    return int(tok)


class WeightFile:
    def __init__(self, path: Path):
        self.data = path.read_bytes()

    def read(self, offset: int, dtype: str, shape) -> np.ndarray:
        sentinel, _mil_dtype, size, data_offset = struct.unpack_from("<IIQQ", self.data, offset)
        if sentinel != BLOB_SENTINEL:
            raise ValueError(f"bad blob sentinel at offset {offset}: {sentinel:#x}")
        np_dtype = NP_DTYPES[dtype]
        count = int(np.prod(shape)) if shape else 1
        expected = count * np.dtype(np_dtype).itemsize
        if size != expected:
            raise ValueError(f"blob at {offset}: size {size} != expected {expected} for {dtype}{shape}")
        arr = np.frombuffer(self.data, dtype=np_dtype, count=count, offset=data_offset)
        return arr.reshape(shape).copy()


def parse_value(cur: Cursor, weights: WeightFile):
    """Parse a literal such as fp16(0x1p-1), string("x"), tensor<int32,[2]>([1,1]) or BLOBFILE."""
    save = cur.pos
    dtype, shape = parse_type(cur)
    inner = cur.until_balanced("(", ")")
    if shape is None:
        if dtype == "string":
            return parse_scalar_token(inner, "string"), "string", None
        val = parse_scalar_token(inner, dtype)
        np_dtype = NP_DTYPES.get(dtype)
        return (np_dtype(val) if np_dtype is not None and dtype != "bool" else val), dtype, None
    inner_s = inner.strip()
    if inner_s.startswith("BLOBFILE"):
        m = re.search(r"offset\s*=\s*uint64\((\d+)\)", inner_s)
        if not m:
            raise ValueError(f"BLOBFILE without offset: {inner_s[:120]!r}")
        return weights.read(int(m.group(1)), dtype, shape), dtype, shape
    if not inner_s.startswith("["):
        raise ValueError(f"unsupported tensor literal at {cur.text[save:save + 120]!r}")
    body = inner_s[1:-1].strip()
    if dtype == "string":
        items = json.loads("[" + body + "]") if body else []
        return np.array(items, dtype=object).reshape(shape), dtype, shape
    items = [parse_scalar_token(t, dtype) for t in body.split(",")] if body else []
    return np.array(items, dtype=NP_DTYPES[dtype]).reshape(shape), dtype, shape


def parse_args(text: str):
    """Split `a = x, b = (y, z)` into {a: 'x', b: ['y', 'z']} (operands are variable names)."""
    args, cur = {}, Cursor(text)
    while True:
        cur.ws()
        if cur.pos >= len(text):
            break
        key = cur.ident()
        cur.expect("=")
        if cur.peek("("):
            items = cur.until_balanced("(", ")")
            args[key] = [s.strip() for s in items.split(",") if s.strip()]
        else:
            cur.ws()
            m = re.compile(r"[A-Za-z_][A-Za-z0-9_]*").match(text, cur.pos)
            if not m:
                raise ValueError(f"unsupported operand at: {text[cur.pos:cur.pos + 80]!r}")
            args[key] = m.group(0)
            cur.pos = m.end()
        cur.ws()
        if cur.peek(","):
            cur.expect(",")
    return args


def split_top_level(text: str) -> list[str]:
    """Split on commas that are not nested inside <...>, [...] or (...)."""
    parts, depth, start = [], 0, 0
    for i, c in enumerate(text):
        if c in "<[(":
            depth += 1
        elif c in ">])":
            depth -= 1
        elif c == "," and depth == 0:
            parts.append(text[start:i])
            start = i + 1
    parts.append(text[start:])
    return [p.strip() for p in parts if p.strip()]


# ---------------------------------------------------------------------------------------------
# Graph rebuild
# ---------------------------------------------------------------------------------------------

def rebuild(mlmodelc: Path) -> tuple[Program, list[str], dict]:
    text = (mlmodelc / "model.mil").read_text(encoding="utf-8")
    weights = WeightFile(mlmodelc / "weights" / "weight.bin")

    m = re.search(r"func\s+main<(\w+)>\((.*?)\)\s*\{", text, re.S)
    if not m:
        raise ValueError("main function not found")
    source_opset = m.group(1)
    input_specs = []
    for part in split_top_level(m.group(2)):
        cur = Cursor(part)
        dtype, shape = parse_type(cur)
        input_specs.append((cur.ident(), dtype, shape))

    body_start = m.end()
    out_m = re.search(r"\}\s*->\s*\((.*?)\);", text[body_start:], re.S)
    if not out_m:
        raise ValueError("function outputs not found")
    output_names = [s.strip() for s in out_m.group(1).split(",")]
    body = text[body_start:body_start + out_m.start()]

    placeholders = {
        name: Placeholder(tuple(shape), dtype=MIL_TYPES[dtype]) for name, dtype, shape in input_specs
    }
    stats = {"source_opset": source_opset, "ops": {}, "consts": 0, "const_dtype_casts": []}
    const_values: dict[str, np.ndarray] = {}

    prog = Program()
    with Function(placeholders, opset_version=ct.target.iOS16) as func:
        env = dict(func.inputs)
        for raw in body.split(";"):
            stmt = raw.strip()
            if not stmt:
                continue
            cur = Cursor(stmt)
            out_dtype, out_shape = parse_type(cur)
            var_name = cur.ident()
            cur.expect("=")
            op = cur.ident()
            args_text = cur.until_balanced("(", ")")
            attrs_text = cur.until_balanced("[", "]") if cur.peek("[") else ""

            if op == "const":
                val_m = re.search(r"(?:^|,)\s*val\s*=", attrs_text)
                if not val_m:
                    raise ValueError(f"const {var_name} has no val")
                vcur = Cursor(attrs_text)
                vcur.pos = val_m.end()
                value, _, _ = parse_value(vcur, weights)
                env[var_name] = mb.const(val=value, name=var_name)
                if isinstance(value, np.ndarray) or isinstance(value, np.generic):
                    const_values[var_name] = np.asarray(value)
                stats["consts"] += 1
                continue

            builder = getattr(mb, op, None)
            if builder is None:
                raise ValueError(f"op {op!r} is not available in coremltools MIL builder")
            refs = parse_args(args_text)
            kwargs = {key: ([env[r] for r in ref] if isinstance(ref, list) else env[ref]) for key, ref in refs.items()}
            # Name each op after its output variable so model I/O names (e.g. `faceprint`) are kept.
            try:
                result = builder(**kwargs, name=var_name)
            except ValueError as err:
                # Newer opsets accept mixed-precision constant parameters (e.g. fp32 PReLU alpha with
                # fp16 x) that `ios16` rejects. Store such constants in x's dtype, which is the precision
                # the runtime computes them in anyway, and retry once.
                if "same data type" not in str(err) or "x" not in kwargs:
                    raise
                target = types.nptype_from_builtin(kwargs["x"].dtype)
                for key, ref in refs.items():
                    if key == "x" or isinstance(ref, list) or ref not in const_values:
                        continue
                    val = const_values[ref]
                    if np.issubdtype(val.dtype, np.floating) and val.dtype != target:
                        cast_name = f"{ref}_as_{np.dtype(target).name}"
                        if cast_name not in env:
                            env[cast_name] = mb.const(val=val.astype(target), name=cast_name)
                            stats["const_dtype_casts"].append(f"{op}.{key}:{ref} {val.dtype}->{np.dtype(target).name}")
                        kwargs[key] = env[cast_name]
                result = builder(**kwargs, name=var_name)
            if isinstance(result, (list, tuple)):
                raise ValueError(f"multi-output op {op!r} is not supported by this tool")
            env[var_name] = result
            stats["ops"][op] = stats["ops"].get(op, 0) + 1

            got_shape = list(result.shape) if result.shape is not None else None
            if out_shape is not None and got_shape is not None and got_shape != out_shape:
                raise ValueError(f"{var_name}: rebuilt shape {got_shape} != original {out_shape}")

        func.set_outputs([env[name] for name in output_names])
        prog.add_function("main", func)
    return prog, output_names, stats


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    src, dst = Path(sys.argv[1]), Path(sys.argv[2])
    prog, outputs, stats = rebuild(src)

    mlmodel = ct.convert(
        prog,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS13,
        compute_precision=ct.precision.FLOAT32,  # keep the original fp16/fp32 mix and casts as-is
        pass_pipeline=ct.PassPipeline.EMPTY,
    )

    meta_path = src / "metadata.json"
    if meta_path.exists():
        meta = json.loads(meta_path.read_text(encoding="utf-8"))[0]
        mlmodel.short_description = meta.get("shortDescription", "")
        mlmodel.author = meta.get("author", "")
        mlmodel.version = meta.get("version", "")
        for k, v in (meta.get("userDefinedMetadata") or {}).items():
            mlmodel.user_defined_metadata[k] = str(v)
    mlmodel.user_defined_metadata["com.recognizeme.downgraded_from_opset"] = stats["source_opset"]

    spec = mlmodel.get_spec()
    if spec.specificationVersion > 7:
        raise SystemExit(f"unexpected specificationVersion {spec.specificationVersion} (want <= 7 for macOS 13)")
    mlmodel.save(str(dst))
    print(json.dumps({
        "source": str(src), "output": str(dst), "outputs": outputs,
        "specificationVersion": spec.specificationVersion, **stats,
    }, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
