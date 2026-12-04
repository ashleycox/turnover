#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Audit frozen detector replays by role, control size, and reviewed exclusions."""

import argparse
from collections import Counter, defaultdict
import importlib.util
import json
from pathlib import Path


def benchmark():
    source = Path(__file__).with_name("benchmark-controls.py")
    spec = importlib.util.spec_from_file_location("benchmark_controls", source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read(path):
    return json.loads(path.read_text())


def replays(path):
    rows = [json.loads(line) for line in path.read_text().splitlines() if line.startswith("{")]
    result = {row["fixture"]: row for row in rows}
    if len(result) != len(rows):
        raise ValueError(f"{path}: repeated fixture in replay")
    return result


def matched_boxes(frame, row, module):
    sx, sy = module.geometry(frame, row)
    boxes = [module.pixel_box(obs, sx, sy) for obs in row["observations"]]
    graph, wrong_role, inside_exclusion = defaultdict(list), set(), set()
    for index, box in enumerate(boxes):
        if any(module.contains_center(region, box) for region in frame["exclusions"]):
            inside_exclusion.add(index)
        for target_index, target in enumerate(frame["targets"]):
            overlap = max(module.iou(target["bounds"], box), module.iou(target.get("readingBounds", target["bounds"]), box))
            if overlap >= 0.35:
                if row["observations"][index]["role"] == target["role"]:
                    graph[target_index].append((index, overlap))
                else:
                    wrong_role.add(index)
    matched = module.matching({index: sorted(edges, key=lambda pair: -pair[1]) for index, edges in graph.items()})
    correct = set(matched.values())
    false = (inside_exclusion | wrong_role) - correct
    return matched, Counter(proposals=len(boxes), reviewedExclusion=len(inside_exclusion - correct),
                            reviewedWrongRole=len(wrong_role - correct - inside_exclusion),
                            unreviewedOrDuplicate=len(boxes) - len(correct) - len(false))


def report(rows, frames, module):
    values = defaultdict(Counter)
    for frame in frames:
        name = frame["name"]
        if name not in rows:
            continue
        row = rows[name]
        matched, counts = matched_boxes(frame, row, module)
        scope = "/".join(frame[key] for key in ("split", "frameSource", "variant"))
        for group in (scope, f"{scope}/{frame['family']}"):
            values[group].update(counts)
            for index, target in enumerate(frame["targets"]):
                role = target["role"]
                short_dimension = min(target["bounds"][2] * frame["width"] / frame["pixelSize"][0],
                                      target["bounds"][3] * frame["height"] / frame["pixelSize"][1])
                size = "under16pt" if short_dimension < 16 else "16to31pt" if short_dimension < 32 else "32ptOrMore"
                values[group].update({"targets": 1, "typed": int(index in matched), f"targets.{role}": 1,
                                      f"typed.{role}": int(index in matched), f"targets.{size}": 1,
                                      f"typed.{size}": int(index in matched)})
    return dict(sorted(values.items()))


def union(baseline, candidate, frames, module, threshold):
    result = {}
    for frame in frames:
        name = frame["name"]
        if name not in baseline or name not in candidate:
            continue
        row = baseline[name]
        other = candidate[name]
        module.geometry(frame, row)
        module.geometry(frame, other)
        kept = list(row["observations"])
        for candidate_box in other["observations"]:
            if candidate_box.get("confidence", 0) < threshold:
                continue
            bounds = module.pixel_box(candidate_box, 1, 1)
            # Keep overlapping baseline geometry and roles. This comparison measures additional opportunities only.
            if any(module.iou(bounds, module.pixel_box(old, 1, 1)) >= 0.30 for old in kept):
                continue
            kept.append(candidate_box)
        result[name] = {**row, "observations": kept}
    return result


def fused_exclusions(rows, frames, module):
    results = {}
    for frame in frames:
        row = rows[frame["name"]]
        sx, sy = module.geometry(frame, row)
        hints = []
        for item in row["observations"]:
            if item["role"] != "image" or item.get("hasHitRect") is not False or "visualCandidateRole" not in item:
                continue
            box = module.pixel_box(item, sx, sy)
            if any(module.contains_center(region, box) for region in frame["exclusions"]):
                hints.append({"role": item["visualCandidateRole"], "pixels": box})
        hits = module.frame_score(frame, row, 0.35, False)["excludedHits"]
        results[frame["name"]] = {"hints": hints, "hitRegions": hits}
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--fused", nargs=2, type=Path, metavar=("BASELINE", "CANDIDATE"))
    args = parser.parse_args()
    frames = read(args.fixtures / "targets.json")
    module = benchmark()
    baseline, candidate = (replays(path) for path in (args.baseline, args.candidate))
    names = {frame["name"] for frame in frames}
    if baseline.keys() != names or candidate.keys() != names:
        raise ValueError("baseline and candidate must record every staged frame")
    merged = union(baseline, candidate, frames, module, threshold=0.50)
    results = {"baseline": report(baseline, frames, module), "candidate": report(candidate, frames, module),
               "supplementAt0.50": report(merged, frames, module)}
    if args.fused:
        for label, path in zip(("baseline", "candidate"), args.fused):
            rows = replays(path)
            if rows.keys() != names:
                raise ValueError(f"{path}: fused replay must record every staged frame")
            exclusions = fused_exclusions(rows, frames, module)
            results[f"{label}FusedExclusions"] = exclusions
            hints = sum(len(frame["hints"]) for frame in exclusions.values())
            hits = sum(len(frame["hitRegions"]) for frame in exclusions.values())
            print(f"{label} fused reviewed exclusion regions: {hints} read-only hints, {hits} hit regions")
    args.output.write_text(json.dumps(results, indent=2) + "\n")
    for label in ("baseline", "candidate", "supplementAt0.50"):
        scores = results[label]
        for scope, counts in scores.items():
            if scope.count("/") == 2:
                print(f"{label} {scope}: {counts['typed']}/{counts['targets']} roles, {counts['proposals']} proposals, "
                      f"{counts['reviewedExclusion']} in exclusions, {counts['reviewedWrongRole']} wrong role, "
                      f"{counts['unreviewedOrDuplicate']} unreviewed or duplicate")


if __name__ == "__main__":
    main()
