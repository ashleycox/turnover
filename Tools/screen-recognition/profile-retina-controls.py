#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Profile Core ML prediction on an already prepared native-resolution control tile."""

import argparse
from collections import Counter
import json
from pathlib import Path
import time

import coremltools as ct
from coremltools.models.compute_plan import MLComputePlan
from PIL import Image


def preferred_devices(path, units):
    plan = MLComputePlan.load_from_path(str(path), units)
    devices = Counter()
    for operation in plan.model_structure.program.functions["main"].block.operations:
        if operation.operator_name == "const":
            continue
        usage = plan.get_compute_device_usage_for_mlprogram_operation(operation)
        devices[type(usage.preferred_compute_device).__name__ if usage else "unreported"] += 1
    return dict(devices)


def profile(path, units, tile, iterations):
    start = time.perf_counter()
    model = ct.models.CompiledMLModel(str(path), compute_units=units)
    load = (time.perf_counter() - start) * 1_000
    for _ in range(12):
        model.predict({"image": tile})
    samples = []
    for _ in range(iterations):
        start = time.perf_counter()
        model.predict({"image": tile})
        samples.append((time.perf_counter() - start) * 1_000)
    samples.sort()
    p50, p95 = (round(samples[round((len(samples) - 1) * p)], 3) for p in (0.50, 0.95))
    return {"loadMs": round(load, 3), "p50Ms": p50, "p95Ms": p95, "iterations": iterations}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("models", type=Path, nargs="+")
    parser.add_argument("--crop", type=int, nargs=2, default=(0, 0), metavar=("X", "Y"))
    parser.add_argument("--iterations", type=int, default=120)
    parser.add_argument("--units", choices=[unit.name for unit in ct.ComputeUnit], nargs="+")
    parser.add_argument("--plan", action="store_true")
    args = parser.parse_args()
    if args.iterations < 12 or any(path.suffix != ".mlmodelc" for path in args.models):
        parser.error("provide compiled .mlmodelc directories and at least 12 timing iterations")
    x, y = args.crop
    with Image.open(args.image) as image:
        if x < 0 or y < 0 or x + 256 > image.width or y + 256 > image.height:
            parser.error("the 256-pixel model tile exceeds the source image")
        tile = image.crop((x, y, x + 256, y + 256)).convert("RGB")
    for path in args.models:
        for unit in args.units or [item.name for item in ct.ComputeUnit]:
            units = ct.ComputeUnit[unit]
            result = profile(path, units, tile, args.iterations)
            if args.plan:
                result["preferredDevices"] = preferred_devices(path, units)
            print(json.dumps({"model": path.name, "computeUnits": unit, **result}), flush=True)


if __name__ == "__main__":
    main()
