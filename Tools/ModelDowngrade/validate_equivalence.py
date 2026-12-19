#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Check that a macOS 13 rebuilt model matches the original compiled model numerically.

Runs both compiled models (`.mlmodelc`) on the same deterministic set of grayscale inputs
(uniform noise, smooth blobs, gradients, flat images) and compares every output:
  - vector outputs: cosine similarity >= --min-cosine and max |diff| <= --max-abs
  - scalar outputs: |diff| <= --max-abs
Also verifies that the new model's compiled metadata allows macOS 13.

Usage:
  python3 validate_equivalence.py <original.mlmodelc> <new.mlmodelc> [--min-cosine X] [--max-abs Y]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

import numpy as np
import coremltools as ct


def input_shapes(mlmodelc: Path) -> dict[str, tuple[int, ...]]:
    text = (mlmodelc / "model.mil").read_text(encoding="utf-8")
    m = re.search(r"func\s+main<\w+>\((.*?)\)\s*\{", text, re.S)
    shapes = {}
    for t, dims, name in re.findall(r"tensor<(\w+),\s*\[([\d,\s]+)\]>\s+(\w+)", m.group(1)):
        shapes[name] = tuple(int(d) for d in dims.split(","))
    return shapes


def make_inputs(shape: tuple[int, ...], count: int, rng: np.random.Generator) -> list[np.ndarray]:
    h, w = shape[-2], shape[-1]
    samples = []
    for i in range(count):
        kind = i % 4
        if kind == 0:
            img = rng.uniform(0, 255, size=(h, w))
        elif kind == 1:  # smooth blobs: upsampled low-res noise
            low = rng.uniform(0, 255, size=(max(2, h // 14), max(2, w // 14)))
            img = np.kron(low, np.ones((14, 14)))[:h, :w]
            img = np.pad(img, ((0, h - img.shape[0]), (0, w - img.shape[1])), mode="edge")
        elif kind == 2:  # gradients with a face-sized bright ellipse
            yy, xx = np.mgrid[0:h, 0:w]
            img = 40 + 120 * (xx / w) + 60 * (yy / h)
            mask = ((xx - w / 2) / (w * 0.32)) ** 2 + ((yy - h / 2) / (h * 0.42)) ** 2 < 1
            img[mask] += rng.uniform(30, 80)
        else:
            img = np.full((h, w), rng.uniform(10, 245))
        samples.append(np.clip(img, 0, 255).astype(np.float32).reshape(shape))
    return samples


def cosine(a: np.ndarray, b: np.ndarray) -> float:
    a, b = a.ravel().astype(np.float64), b.ravel().astype(np.float64)
    na, nb = np.linalg.norm(a), np.linalg.norm(b)
    if na == 0 or nb == 0:
        return 1.0 if na == nb else 0.0
    return float(a @ b / (na * nb))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("original")
    ap.add_argument("new")
    ap.add_argument("--min-cosine", type=float, default=0.9995)
    ap.add_argument("--max-abs", type=float, default=0.02)
    ap.add_argument("--samples", type=int, default=32)
    args = ap.parse_args()

    orig_path, new_path = Path(args.original), Path(args.new)
    meta = json.loads((new_path / "metadata.json").read_text(encoding="utf-8"))[0]
    avail = meta.get("availability", {}).get("macOS", "?")
    spec_version = meta.get("specificationVersion")
    print(f"new model: specificationVersion={spec_version} availability.macOS={avail}")
    if spec_version is None or int(spec_version) > 7:
        print("FAIL: new model specificationVersion must be <= 7 for macOS 13")
        return 1
    if avail != "?" and tuple(int(x) for x in avail.split(".")) > (13, 0):
        print(f"FAIL: new model requires macOS {avail}")
        return 1

    shapes = input_shapes(orig_path)
    if shapes != input_shapes(new_path):
        print(f"FAIL: input signature differs: {shapes} vs {input_shapes(new_path)}")
        return 1

    orig = ct.models.CompiledMLModel(str(orig_path), compute_units=ct.ComputeUnit.CPU_ONLY)
    new_cpu = ct.models.CompiledMLModel(str(new_path), compute_units=ct.ComputeUnit.CPU_ONLY)
    new_all = ct.models.CompiledMLModel(str(new_path), compute_units=ct.ComputeUnit.ALL)

    rng = np.random.default_rng(20261219)
    inputs = {name: make_inputs(shape, args.samples, rng) for name, shape in shapes.items()}
    worst: dict[str, dict[str, float]] = {}
    failed = False
    for i in range(args.samples):
        feed = {name: values[i] for name, values in inputs.items()}
        a = orig.predict(feed)
        b = new_cpu.predict(feed)
        new_all.predict(feed)  # must load & run with ANE/GPU allowed too
        if set(a) != set(b):
            print(f"FAIL: output names differ: {sorted(a)} vs {sorted(b)}")
            return 1
        for key in a:
            va, vb = np.asarray(a[key], dtype=np.float64), np.asarray(b[key], dtype=np.float64)
            if va.shape != vb.shape:
                print(f"FAIL: {key} shape {va.shape} vs {vb.shape}")
                return 1
            stats = worst.setdefault(key, {"min_cosine": 1.0, "max_abs": 0.0})
            diff = float(np.max(np.abs(va - vb))) if va.size else 0.0
            stats["max_abs"] = max(stats["max_abs"], diff)
            if va.size > 1:
                stats["min_cosine"] = min(stats["min_cosine"], cosine(va, vb))

    for key, stats in sorted(worst.items()):
        ok = stats["max_abs"] <= args.max_abs and stats["min_cosine"] >= args.min_cosine
        failed |= not ok
        print(f"{'OK  ' if ok else 'FAIL'} {key}: min_cosine={stats['min_cosine']:.6f} max_abs={stats['max_abs']:.6f}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
