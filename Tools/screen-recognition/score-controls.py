#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare recognition reports against Create ML annotations in image pixels."""

import argparse
import json
import math
import statistics
from collections import Counter
from pathlib import Path


ROLES = ("button", "checkBox", "radioButton", "popUpButton", "editableText", "slider", "progressBar")
ROLE_NAMES = {"textField": "editableText", "searchField": "editableText"}


def rectangle(item, centre=False):
    shift = 0.5 if centre else 0
    return (item["x"] - item["width"] * shift, item["y"] - item["height"] * shift,
            item["width"], item["height"])


def overlap(a, b):
    ax, ay, aw, ah = a
    bx, by, bw, bh = b
    width = max(0, min(ax + aw, bx + bw) - max(ax, bx))
    height = max(0, min(ay + ah, by + bh) - max(ay, by))
    shared = width * height
    union = aw * ah + bw * bh - shared
    return shared / union if union else 0


def point_scale(row):
    if "geometry" not in row:
        return 1, 1  # Older probe output uses image pixels as points.
    try:
        geometry = row["geometry"]
        width, height, px, py = (geometry[name] for name in ("pointWidth", "pointHeight", "pixelWidth", "pixelHeight"))
        if not all(math.isfinite(n) and n > 0 for n in (width, height, px, py)):
            raise ValueError
    except (TypeError, KeyError, ValueError) as error:
        raise ValueError(f"{row['fixture']}: invalid replay geometry") from error
    return px / width, py / height


def pixel_rectangle(item, sx, sy):
    x, y, width, height = rectangle(item)
    return x * sx, y * sy, width * sx, height * sy


def match(targets, observations, min_iou):
    candidates = []
    for ai, (role, box) in enumerate(targets):
        for bi, (other_role, other_box) in enumerate(observations):
            if role == other_role and (iou := overlap(box, other_box)) >= min_iou:
                candidates.append((iou, ai, bi))
    used_a, used_b, hits = set(), set(), Counter()
    for _, ai, bi in sorted(candidates, reverse=True):
        if ai in used_a or bi in used_b:
            continue
        used_a.add(ai)
        used_b.add(bi)
        hits[targets[ai][0]] += 1
    return hits, Counter(role for index, (role, _) in enumerate(observations) if index not in used_b)


def score(expected, reported, min_iou, confidence):
    hits, spurious, totals, hit_geometry, visual_candidates = (Counter() for _ in range(5))
    spurious_candidates = Counter()
    timings = []
    for name, annotations in expected.items():
        row = reported[name]
        timings.append(row["milliseconds"])
        sx, sy = point_scale(row)
        targets = [(ROLE_NAMES.get(item["label"], item["label"]), rectangle(item["coordinates"], centre=True))
                   for item in annotations]
        observations, actionable, hints = [], [], []
        for item in row["observations"]:
            if item.get("confidence", 1) < confidence:
                continue
            candidate = item.get("visualCandidateRole")
            role = ROLE_NAMES.get(item["role"], item["role"])
            if candidate is not None and role == "image" and not item.get("hasHitRect", False):
                hints.append((ROLE_NAMES.get(candidate, candidate), pixel_rectangle(item, sx, sy)))
            if role in ROLES:
                observed = (role, pixel_rectangle(item.get("hitRect", item), sx, sy))
                observations.append(observed)
                if item.get("hasHitRect", False):
                    actionable.append(observed)
        totals.update(role for role, _ in targets)
        matched, extra = match(targets, observations, min_iou)
        hits.update(matched)
        spurious.update(extra)
        hit_geometry.update(match(targets, actionable, min_iou)[0])
        matched_hints, extra_hints = match(targets, hints, min_iou)
        visual_candidates.update(matched_hints)
        spurious_candidates.update(extra_hints)
    return totals, hits, hit_geometry, visual_candidates, spurious, spurious_candidates, timings


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("annotations", type=Path)
    parser.add_argument("reports", nargs="+", type=Path)
    parser.add_argument("--confidence", type=float, default=0)
    parser.add_argument("--iou", type=float, default=0.35)
    args = parser.parse_args()
    rows = json.loads(args.annotations.read_text())
    expected = {Path(row["imagefilename"]).stem: row["annotation"] for row in rows}
    for report in args.reports:
        observed = {row["fixture"]: row for line in report.read_text().splitlines() if line.startswith("{")
                    for row in [json.loads(line)]}
        if missing := expected.keys() - observed.keys():
            raise SystemExit(f"{report}: {len(missing)} annotated frames missing from report")
        try:
            (totals, hits, hit_geometry, visual_candidates, spurious,
             spurious_candidates, timings) = score(expected, observed, args.iou, args.confidence)
        except ValueError as error:
            parser.error(str(error))
        print(f"{report.name} ({len(expected)} frames)")
        for role in ROLES:
            print(f"  {role:14} {hits[role]:3}/{totals[role]:3} matches, "
                  f"{hit_geometry[role]:3} with hit geometry, {visual_candidates[role]:3} read-only candidates, "
                  f"{spurious[role]:3} unmatched typed, {spurious_candidates[role]:3} unmatched candidates")
        print(f"  total          {sum(hits.values())}/{sum(totals.values())} matches, "
              f"{sum(hit_geometry.values())} with hit geometry, {sum(visual_candidates.values())} read-only candidates, "
              f"{sum(spurious.values())} unmatched typed, {sum(spurious_candidates.values())} unmatched candidates")
        warm = sorted(timings[1:] or timings)
        print(f"  first {timings[0]:.1f} ms, warm median {statistics.median(warm):.1f} ms, "
              f"warm p95 {warm[round((len(warm)-1) * 0.95)]:.1f} ms")


if __name__ == "__main__":
    main()
