#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Stage and score full-window and cropped screen recognition replays."""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
import math
from pathlib import Path
import re
import shutil
import statistics
import subprocess


def read_json(path):
    return json.loads(path.read_text())


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")


def dimensions(value):
    if (not isinstance(value, list) or len(value) != 2 or
            not all(type(n) in (int, float) and math.isfinite(n) and n > 0 for n in value)):
        raise ValueError(f"invalid dimensions {value!r}")
    return value


def rect(value):
    if (not isinstance(value, list) or len(value) != 4 or
            not all(type(n) in (int, float) and math.isfinite(n) for n in value)):
        raise ValueError(f"invalid rectangle {value!r}")
    dimensions(value[2:])
    return value


def contained(outer, inner):
    x, y, w, h = outer
    a, b, c, d = inner
    return x <= a and y <= b and a + c <= x + w and b + d <= y + h


def translate(box, crop):
    x, y, width, height = box
    return [x - crop[0], y - crop[1], width, height]


def prepare(manifest, images, output):
    from PIL import Image

    versions = read_json(manifest)
    if versions.get("version") != 1:
        raise ValueError("unsupported manifest version")
    output.mkdir(parents=True, exist_ok=True)
    records = []
    names = set()
    for capture in versions["captures"]:
        source = images / capture["source"]
        with source.open("rb") as raw:
            digest = hashlib.file_digest(raw, "sha256").hexdigest()
        if "sha256" in capture and capture["sha256"] != digest:
            raise ValueError(f"{source}: original capture bytes changed")
        with Image.open(source) as image:
            width, height = image.size
            if [width, height] != dimensions(capture["size"]):
                raise ValueError(f"{source}: original pixel dimensions changed")
            extent = [0, 0, width, height]
            for target in capture["targets"]:
                if not contained(extent, rect(target["bounds"])):
                    raise ValueError(f"{source}: target {target['id']} exceeds its capture")
                if "readingBounds" in target and not contained(extent, rect(target["readingBounds"])):
                    raise ValueError(f"{source}: reading bounds for {target['id']} exceed its capture")
                if "hitBounds" in target and not contained(extent, rect(target["hitBounds"])):
                    raise ValueError(f"{source}: hit bounds for {target['id']} exceed its capture")
                if target.get("route") not in (None, "pointer", "enter", "space", "read-only"):
                    raise ValueError(f"{source}: unknown route for {target['id']}")
            capture_ids = {target["id"] for target in capture["targets"]}
            if len(capture_ids) != len(capture["targets"]):
                raise ValueError(f"{source}: duplicate target IDs")
            panels = capture.get("panels")
            if panels is None:
                panels = [frame["crop"] for frame in capture["frames"] if "crop" in frame
                          and any(contained(frame["crop"], target["bounds"]) for target in capture["targets"])]
            panels = [rect(panel) for panel in panels]
            if any(not contained(extent, panel) for panel in panels):
                raise ValueError(f"{source}: a reviewed panel exceeds its capture")
            for frame in capture["frames"]:
                name = frame["name"]
                if not re.fullmatch(r"[a-zA-Z0-9_-]+", name) or name in names:
                    raise ValueError(f"{source}: invalid or duplicate fixture name {name!r}")
                names.add(name)
                crop = rect(frame.get("crop", extent))
                if not all(type(v) is int for v in crop) or not contained(extent, crop):
                    raise ValueError(f"{name}: invalid crop")
                geometry = frame["geometry"]
                if geometry == "capture":
                    point_width, point_height = dimensions(capture["points"])
                    scale_x, scale_y = width / point_width, height / point_height
                elif geometry in ("assumed", "simulated"):
                    density = frame["backingScale"]
                    dimensions([density, density])
                    scale_x = scale_y = density
                else:
                    raise ValueError(f"{name}: invalid geometry source {geometry!r}")
                point_width, point_height = crop[2] / scale_x, crop[3] / scale_y
                geometry_key = geometry if geometry == "capture" else f"{geometry}-{density:g}x"
                targets = []
                for target in capture["targets"]:
                    if not contained(crop, target["bounds"]):
                        continue
                    shifted = {**target, "bounds": translate(target["bounds"], crop)}
                    for key in ("readingBounds", "hitBounds"):
                        if key in shifted:
                            shifted[key] = translate(shifted[key], crop)
                    targets.append(shifted)
                exclusions = []
                for box in capture.get("exclusions", []):
                    if contained(crop, rect(box)):
                        exclusions.append(translate(box, crop))
                path = output / f"{name}.png"
                x, y, w, h = crop
                if crop == extent:
                    shutil.copyfile(source, path)
                else:
                    image.crop((x, y, x + w, y + h)).save(path)
                records.append({
                    "name": name, "family": capture["family"], "split": capture["split"],
                    "source": capture["source"], "captureSHA256": digest,
                    "variant": "full" if crop == extent else "crop",
                    "width": point_width, "height": point_height, "frameSource": geometry_key,
                    "pixelSize": [w, h], "targets": targets, "exclusions": exclusions,
                    "knownAreas": [
                        [left / scale_x, top / scale_y, panel_w / scale_x, panel_h / scale_y]
                        for left, top, panel_w, panel_h in panels
                    ] if crop == extent else [],
                })
    if not records:
        raise ValueError("manifest has no frames")
    write_json(output / "targets.json", records)
    write_json(output / "fixtures.json", [{key: record[key] for key in ("name", "width", "height", "frameSource", "knownAreas")}
                                         for record in records])


def replay(probe, fixtures, output, model, timeout, layouts=False, prepare_accurate_ocr=False):
    output.mkdir(parents=True, exist_ok=True)
    detail = ["--with-detail"]
    if prepare_accurate_ocr:
        detail.append("--prepare-accurate-ocr")
    scans = {"vision": detail}
    if model is not None:
        scans["combined"] = [*detail, "--control-model", str(model.resolve())]
        scans["model"] = ["--control-model", str(model.resolve()), "--control-model-only",
                          "--control-model-tiles", "8", "--control-model-confidence", "0.30"]
        if layouts:
            for name in ("density", "scheduled", "known"):
                scans[name] = ["--control-model", str(model.resolve()), "--control-model-only",
                               "--control-model-layout", name]
    for name, flags in scans.items():
        path = output / f"{name}.jsonl"
        partial = path.with_suffix(".partial")
        command = [str(probe.resolve()), "--live-screen-fixtures", str(fixtures.resolve()), *flags]
        with partial.open("w") as report, path.with_suffix(".stderr").open("w") as errors:
            subprocess.run(command, timeout=timeout, check=True, stdout=report, stderr=errors)
        partial.replace(path)


def iou(first, second):
    a, b, c, d = first
    x, y, w, h = second
    shared = max(0, min(a + c, x + w) - max(a, x)) * max(0, min(b + d, y + h) - max(b, y))
    union = c * d + w * h - shared
    return shared / union if union else 0


def contains_center(outer, inner):
    a, b, c, d = outer
    x, y, w, h = inner
    return a <= x + w / 2 < a + c and b <= y + h / 2 < b + d


def pixel_box(item, sx, sy):
    return [item["x"] * sx, item["y"] * sy, item["width"] * sx, item["height"] * sy]


def geometry(frame, report):
    supplied = report["geometry"]
    expected = {"pixelWidth": frame["pixelSize"][0], "pixelHeight": frame["pixelSize"][1],
                "pointWidth": frame["width"], "pointHeight": frame["height"]}
    if any(not math.isclose(value, supplied[key]) for key, value in expected.items()):
        raise ValueError(f"{frame['name']}: report and annotation frame geometry differ")
    if supplied["frameSource"] != frame["frameSource"]:
        raise ValueError(f"{frame['name']}: report and annotation geometry sources differ")
    return supplied["pixelWidth"] / supplied["pointWidth"], supplied["pixelHeight"] / supplied["pointHeight"]


def matching(graph):
    # Change earlier assignments when necessary, so one overlapping detection does not get credit
    # twice or crowd out a second candidate that could match a different control.
    owners = {}

    def assign(target, seen):
        for index, _ in graph[target]:
            if index in seen:
                continue
            seen.add(index)
            previous = owners.get(index)
            if previous is None or assign(previous, seen):
                owners[index] = target
                return True
        return False

    for target in sorted(graph, key=lambda key: (len(graph[key]), key)):
        assign(target, set())
    return {target: index for index, target in owners.items()}


def known_state(item, target):
    for key, expected in target["state"].items():
        if key == "position":
            actual = item.get(key)
            if actual is None:
                value = item.get("value", "")
                percent = re.fullmatch(r"\s*(\d+(?:\.\d+)?)\s*%\s*", value) if isinstance(value, str) else None
                if percent:
                    actual = float(percent[1]) / 100
            if not isinstance(actual, (int, float)) or abs(actual - expected) > target.get("positionTolerance", 0.035):
                return False
        elif key not in item or type(item[key]) is not type(expected) or item[key] != expected:
            return False
    return True


def route_geometry(item, target):
    route = target["route"]
    if route == "pointer":
        hit = item["hitPixels"]
        return (item.get("hasHitRect") is True and hit is not None
                and contains_center(target.get("hitBounds", target["bounds"]), hit))
    if route == "read-only":
        return not item["hasHitRect"] and item.get("keyboardActivation") is None
    return item.get("keyboardActivation") == route and item.get("keyboardChoiceIndex", -1) >= 0


def frame_score(frame, report, min_iou, proposals_only):
    sx, sy = geometry(frame, report)
    observations = [{**item, "pixels": pixel_box(item, sx, sy),
                     "hitPixels": pixel_box(item["hitRect"], sx, sy) if "hitRect" in item else None}
                    for item in report["observations"]]
    names = ("discovered", "role") if proposals_only else ("discovered", "role", "hint", "state", "route")
    edges = {name: defaultdict(list) for name in names}
    totals = Counter()
    for target_index, target in enumerate(frame["targets"]):
        totals.update(("discovered", "role") if proposals_only else ("discovered", "role", "hint"))
        for field in ("state", "route"):
            if field in target and not proposals_only:
                totals[field] += 1
        for i, item in enumerate(observations):
            hit_overlap = iou(target.get("hitBounds", target["bounds"]), item["hitPixels"]) if item["hitPixels"] else 0
            affinity = max(iou(target["bounds"], item["pixels"]),
                           iou(target.get("readingBounds", target["bounds"]), item["pixels"]), hit_overlap)
            if affinity < min_iou:
                continue
            # Static captions and loose shapes count as discovery, without assuming their role.
            edges["discovered"][target_index].append((i, affinity))
            if (not proposals_only and item["role"] == "image" and item.get("visualCandidateRole") == target["role"]
                    and item.get("hasHitRect") is False):
                edges["hint"][target_index].append((i, affinity))
            if item["role"] != target["role"]:
                continue
            edges["role"][target_index].append((i, affinity))
            if not proposals_only:
                if "state" in target and known_state(item, target):
                    edges["state"][target_index].append((i, affinity))
                if "route" in target and route_geometry(item, target):
                    edges["route"][target_index].append((i, affinity))
    matches = {name: matching({target: sorted(candidates, key=lambda candidate: (-candidate[1], candidate[0]))
                              for target, candidates in graph.items()})
               for name, graph in edges.items()}
    detail = []
    route_totals, route_matches = Counter(), Counter()
    for index, target in enumerate(frame["targets"]):
        observations_by_stage = {}
        for stage in names:
            if index in matches[stage]:
                item = observations[matches[stage][index]]
                observations_by_stage[stage] = {
                    key: item[key] for key in ("role", "label", "pixels", "hitPixels", "checked", "selected",
                                               "focused", "enabled", "value", "position", "keyboardActivation",
                                               "visualCandidateRole") if key in item
                }
        required = ["discovered", "role"] + [stage for stage in ("state", "route")
                                             if stage in target and not proposals_only]
        missing = [stage for stage in required if stage not in observations_by_stage]
        if not proposals_only and (route := target.get("route")):
            route_totals[route] += 1
            if "route" in observations_by_stage:
                route_matches[route] += 1
        detail.append({"target": target, "observations": observations_by_stage, "missingStages": missing})
    excluded = [item for item in observations if item.get("hasHitRect") and item["hitPixels"] and
                any(contains_center(box, item["hitPixels"]) for box in frame["exclusions"])]
    return {
        "name": frame["name"], "group": [frame["split"], frame["family"], frame["frameSource"], frame["variant"]],
        "matched": {stage: len(items) for stage, items in matches.items()}, "totals": dict(totals),
        "routeMatched": dict(route_matches), "routeTotals": dict(route_totals),
        "unmatchedHints": sum(item["role"] == "image" and item.get("hasHitRect") is False and "visualCandidateRole" in item
                              for item in observations) - len(matches.get("hint", {})),
        "excludedHits": [{"role": item["role"], "label": item.get("label", ""), "hitPixels": item["hitPixels"]}
                         for item in excluded],
        "milliseconds": report["milliseconds"], "fastScan": report.get("fastScan"), "details": detail,
    }


def score(fixtures, report_path, output, min_iou, proposals_only):
    frames = read_json(fixtures / "targets.json")
    rows = [json.loads(line) for line in report_path.read_text().splitlines() if line.startswith("{")]
    reported = {row["fixture"]: row for row in rows}
    names = {frame["name"] for frame in frames}
    if len(reported) != len(rows) or names != reported.keys():
        raise ValueError(f"report frame mismatch (missing {sorted(names - reported.keys())}, extra {sorted(reported.keys() - names)})")
    results = [frame_score(frame, reported[frame["name"]], min_iou, proposals_only) for frame in frames]
    if output is not None:
        write_json(output, results)
    groups = defaultdict(list)
    for result in results:
        groups[tuple(result["group"])].append(result)
    print("split / family / geometry / variant: discovery, role, hint, state, route; extras; detection time")
    for group, entries in sorted(groups.items()):
        matched, totals = Counter(), Counter()
        route_matches, route_totals = Counter(), Counter()
        for entry in entries:
            matched.update(entry["matched"])
            totals.update(entry["totals"])
            route_matches.update(entry["routeMatched"])
            route_totals.update(entry["routeTotals"])
        fields = ("discovered", "role") if proposals_only else ("discovered", "role", "hint", "state")
        stages = ", ".join(f"{stage} {matched[stage]}/{totals[stage]}" for stage in fields if totals[stage])
        routes = ", ".join(f"{route} {route_matches[route]}/{total}" for route, total in sorted(route_totals.items()))
        excluded = sum(len(entry["excludedHits"]) for entry in entries)
        unmatched_hints = sum(entry["unmatchedHints"] for entry in entries)
        elapsed = statistics.median(entry["milliseconds"] for entry in entries)
        print(f"{' / '.join(group)}: {stages or 'no positive targets'}{'; ' + routes if routes else ''}; "
              f"{unmatched_hints} unmatched hints, {excluded} reviewed exclusion hits; {elapsed:.1f} ms median")


def funnel(fixtures, results, output, min_iou):
    def reports(name):
        lines = (results / f"{name}.jsonl").read_text().splitlines()
        return {row["fixture"]: row for row in map(json.loads, (line for line in lines if line.startswith("{")))}

    by_layout = {name: reports(name) for name in ("model", "density", "scheduled", "known", "combined")}
    rows, totals = [], defaultdict(Counter)
    for frame in read_json(fixtures / "targets.json"):
        name = frame["name"]
        if name not in by_layout["known"]:
            continue
        scores = {layout: frame_score(frame, captures[name], min_iou, layout != "combined")["details"]
                  for layout, captures in by_layout.items()}
        sx, sy = geometry(frame, by_layout["scheduled"][name])
        tiles = {
            layout: [[x * sx + 3, y * sy + 3, w * sx - 6, h * sy - 6] for x, y, w, h in captures[name]["tiles"]]
            for layout, captures in by_layout.items() if layout != "combined"
        }
        group = (frame["family"], frame["frameSource"])
        for index, target in enumerate(frame["targets"]):
            stages = {layout + " covered": any(contained(tile, target["bounds"]) for tile in selected)
                      for layout, selected in tiles.items()}
            stages.update({layout + " role": "role" in scores[layout][index]["observations"] for layout in tiles})
            for stage in ("hint", "role", "route"):
                stages["published " + stage] = stage in scores["combined"][index]["observations"]
            if stages["published route"]:
                outcome = "route published"
            elif stages["published role"] or stages["published hint"]:
                outcome = "item published without its reviewed route"
            elif stages["scheduled role"]:
                outcome = "model role was not published"
            elif stages["known role"] and not stages["scheduled covered"]:
                outcome = "model recognized role when directed to the panel"
            elif stages["scheduled covered"]:
                outcome = "tiles covered the target without a matching model role"
            else:
                outcome = "tiles did not cover the target"
            rows.append({"fixture": name, "target": target["id"], "stages": stages, "outcome": outcome})
            totals[group].update({"targets": 1, **{stage: int(passed) for stage, passed in stages.items()}})
    if not rows:
        raise ValueError("no full windows with known panels were replayed")
    if output is not None:
        write_json(output, rows)
    for (family, geometry_key), counts in sorted(totals.items()):
        total = counts.pop("targets")
        stages = ", ".join(f"{stage} {matches}/{total}" for stage, matches in counts.items())
        print(f"{family} / {geometry_key}: {stages}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare_args = commands.add_parser("prepare", help="Create replay fixtures and translated pixel truth")
    prepare_args.add_argument("manifest", type=Path)
    prepare_args.add_argument("images", type=Path)
    prepare_args.add_argument("output", type=Path)
    replay_args = commands.add_parser("replay", help="Run Vision and optional Core ML through the offline probe")
    replay_args.add_argument("probe", type=Path)
    replay_args.add_argument("fixtures", type=Path)
    replay_args.add_argument("output", type=Path)
    replay_args.add_argument("--model", type=Path)
    replay_args.add_argument("--timeout", type=int, default=600)
    replay_args.add_argument("--layouts", action="store_true", help="Also compare scheduled and reviewed panel crops")
    replay_args.add_argument("--prepare-accurate-ocr", action="store_true",
                             help="Warm the isolated numeric OCR worker before timing the detailed scans")
    score_args = commands.add_parser("score", help="Compare recognition stages to the same reviewed targets")
    score_args.add_argument("fixtures", type=Path)
    score_args.add_argument("report", type=Path)
    score_args.add_argument("--json", type=Path)
    score_args.add_argument("--iou", type=float, default=0.35)
    score_args.add_argument("--model-only", action="store_true")
    funnel_args = commands.add_parser("funnel", help="Attribute full-window misses to coverage, role, or publication")
    funnel_args.add_argument("fixtures", type=Path)
    funnel_args.add_argument("results", type=Path)
    funnel_args.add_argument("--json", type=Path)
    funnel_args.add_argument("--iou", type=float, default=0.35)
    args = parser.parse_args()
    try:
        if args.command == "prepare":
            prepare(args.manifest, args.images, args.output)
        elif args.command == "replay":
            if args.layouts and args.model is None:
                parser.error("--layouts requires --model")
            replay(args.probe, args.fixtures, args.output, args.model, args.timeout,
                   layouts=args.layouts, prepare_accurate_ocr=args.prepare_accurate_ocr)
        elif args.command == "funnel" and 0 < args.iou <= 1:
            funnel(args.fixtures, args.results, args.json, args.iou)
        elif 0 < args.iou <= 1:
            score(args.fixtures, args.report, args.json, args.iou, args.model_only)
        else:
            parser.error("--iou must be in (0, 1]")
    except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
