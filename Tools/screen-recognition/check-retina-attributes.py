#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Measure checked and interaction-evidence scores on held-out recorded transitions."""

import argparse
from collections import Counter, defaultdict
import json
import math
from pathlib import Path
import statistics
import time

import coremltools as ct
from coremltools.models.compute_plan import MLComputePlan
import numpy as np
from PIL import Image


def state(role, value):
    if role not in ("checkBox", "radioButton"):
        return None
    if value in (1, "1", "checked", "on", True):
        return True
    if value in (0, "0", "unchecked", "off", False):
        return False
    return None


def tile(image, box, side):
    x, y, width, height = box
    w, h = min(image.width, side), min(image.height, side)
    left = max(0, min(round(x + width / 2 - w / 2), image.width - w))
    top = max(0, min(round(y + height / 2 - h / 2), image.height - h))
    region = image.crop((left, top, left + w, top + h))
    padded_side = max(w, h, 280)
    px, py = (padded_side - w) // 2, (padded_side - h) // 2
    canvas = Image.new("RGB", (padded_side, padded_side), region.getpixel((0, 0)))
    canvas.paste(region, (px, py))
    target = ((x - left + px) / padded_side, (y - top + py) / padded_side, width / padded_side, height / padded_side)
    return canvas.resize((256, 256), Image.Resampling.BILINEAR), target


def iou(a, b):
    x, y, w, h = a
    u, v, r, s = b
    shared = max(0, min(x + w, u + r) - max(x, u)) * max(0, min(y + h, v + s) - max(y, v))
    return shared / (w * h + r * s - shared)


def locate(heat, boxes, role, target):
    rows, cols = np.where(heat[role] >= 0.30)
    grid = heat.shape[-1]
    candidates = []
    for row, col in zip(rows, cols):
        dx, dy, width, height = boxes[:, row, col] / grid
        center_x, center_y = col / grid + dx, row / grid + dy
        bounds = (center_x - width / 2, center_y - height / 2, width, height)
        if iou(bounds, target) >= 0.35:
            candidates.append((float(heat[role, row, col]), int(row), int(col)))
    return max(candidates, default=None)


def expected_examples(manifest):
    for sequence in json.loads(manifest.read_text())["sequences"]:
        if sequence["split"] != "holdout":
            raise ValueError("the attribute replay requires held-out transitions only")
        phases = sequence["frames"]
        kind = sequence["kind"]
        before = phases["before"]
        after = phases.get("after")
        actionable = False if kind in ("disabled", "decoration", "readOnly") else None
        if kind == "enabled" and after is not None and before.get("value") != after.get("value"):
            actionable = True
        for phase, item in phases.items():
            checked = state(sequence["role"], item.get("value"))
            # Report action evidence once per sequence. Consecutive checked states are different visual targets.
            interaction = actionable if phase == "before" else None
            if checked is not None or interaction is not None:
                yield sequence, phase, manifest.parent / item["image"], tuple(item["rect"]), (checked, interaction)


def outcome(probability, expected, low, high):
    if probability is None:
        return "notLocalised"
    if low < probability < high:
        return "abstained"
    return "correct" if (probability >= high) == expected else "wrong"


def percentiles(values):
    return {"p50": statistics.median(values), "p95": sorted(values)[math.ceil(len(values) * 0.95) - 1]}


def measure(model, picture, iterations):
    values = []
    for index in range(iterations + 5):
        start = time.perf_counter()
        model.predict({"image": picture})
        if index >= 5:
            values.append((time.perf_counter() - start) * 1000)
    return percentiles(values)


def paired_changes(state_rows, mode):
    checks = defaultdict(dict)
    for row in state_rows:
        if row["attribute"] == "checked":
            checks[(row["family"], row["id"])][row["phase"]] = row
    counts = {"changed": Counter(), "unchanged": Counter()}
    for phases in checks.values():
        if "before" not in phases or "after" not in phases:
            continue
        before, after = (phases[phase] for phase in ("before", "after"))
        expected = before["value"] != after["value"]
        score = counts["changed" if expected else "unchanged"]
        if before[mode] is None or after[mode] is None:
            score["notLocalised"] += 1
        else:
            predicted = (before[mode] >= 0.50) != (after[mode] >= 0.50)
            score["correct" if predicted == expected else "wrong"] += 1
    return counts


def placement(path):
    plan = MLComputePlan.load_from_path(str(path), ct.ComputeUnit.CPU_AND_NE)
    result = Counter()
    for operation in plan.model_structure.program.functions["main"].block.operations:
        if operation.operator_name == "const":
            continue
        device = plan.get_compute_device_usage_for_mlprogram_operation(operation)
        result[type(device.preferred_compute_device).__name__ if device else "unreported"] += 1
    return dict(result)


def load(path, units):
    if path.suffix == ".mlmodelc":
        return ct.models.CompiledMLModel(str(path), compute_units=units)
    return ct.models.MLModel(str(path), compute_units=units)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("transitions", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--tile", type=int, default=336)
    parser.add_argument("--iterations", type=int, default=48)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--compiled", type=Path, help="compiled candidate for the Core ML execution plan")
    args = parser.parse_args()
    units = (("cpu", ct.ComputeUnit.CPU_ONLY), ("cpuAndNeuralEngine", ct.ComputeUnit.CPU_AND_NE))
    if args.tile < 96 or args.iterations < 10:
        parser.error("use at least a 96-pixel tile and 10 timing iterations")
    if args.model.suffix != ".mlpackage":
        parser.error("provide the candidate's .mlpackage for its attribute schema")
    model = load(args.model, units[-1][1])
    metadata = model.user_defined_metadata
    roles = json.loads(metadata["turnover.visualControls.labels"])
    attributes = json.loads(metadata["turnover.visualControls.attributes"])
    report = {"tilePixels": args.tile, "predictionMilliseconds": {}, "stateRows": []}
    examples = list(expected_examples(args.transitions))
    if not examples:
        parser.error("the transition manifest has no checked state or interaction evidence")
    for sequence, phase, path, rect, labels in examples:
        with Image.open(path) as source:
            picture, target = tile(source.convert("RGB"), rect, args.tile)
        output = model.predict({"image": picture})
        heatmap, boxes, confidence = (output[name][0] for name in ("heatmap", "boxes", "attributes"))
        grid = heatmap.shape[-1]
        cx, cy = (min(grid - 1, max(0, math.floor((a + b / 2) * grid))) for a, b in zip(target[:2], target[2:]))
        role = sequence["role"]
        detection = locate(heatmap, boxes, roles.index(role), target) if role in roles else None
        for index, expected in enumerate(labels):
            if expected is None:
                continue
            anchor = float(confidence[index, cy, cx])
            located = float(confidence[index, detection[1], detection[2]]) if detection else None
            report["stateRows"].append({"family": sequence["family"], "role": role, "id": sequence["id"],
                                        "phase": phase, "kind": sequence["kind"], "attribute": attributes[index],
                                        "value": expected, "oracleCentre": anchor, "localised": located})
    timeline_image = picture
    for name, compute in units:
        for label, path in (("retina", args.model), ("bundled", args.baseline)):
            if path is not None:
                runtime = load(path, compute)
                report["predictionMilliseconds"][f"{label}.{name}"] = measure(runtime, timeline_image, args.iterations)
    report["preferredComputeDevices"] = {
        label: placement(path) for label, path in (("retina", args.compiled), ("bundled", args.baseline))
        if path is not None and path.suffix == ".mlmodelc"
    }
    for scope in ("all", "checked", "interactionEvidence"):
        selected = [row for row in report["stateRows"] if scope == "all" or row["attribute"] == scope]
        for mode in ("oracleCentre", "localised"):
            for name, bounds in (("threshold0.50", (0.50, 0.50)), ("highConfidence", (0.35, 0.65))):
                by_class = defaultdict(Counter)
                for row in selected:
                    by_class[str(row["value"]).lower()][outcome(row[mode], row["value"], *bounds)] += 1
                report[f"{scope}.{mode}.{name}"] = dict(by_class)
    report["pairedCheckedChange"] = {mode: paired_changes(report["stateRows"], mode)
                                     for mode in ("oracleCentre", "localised")}
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    del report["stateRows"]
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
