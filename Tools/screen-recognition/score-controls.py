#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare recognition reports against Create ML annotations in image pixels."""

import argparse
import json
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


def score(expected, reported, min_iou, confidence):
    hits, spurious, totals, actionable = (Counter() for _ in range(4))
    timings = []
    for name, annotations in expected.items():
        row = reported[name]
        timings.append(row["milliseconds"])
        targets = [(ROLE_NAMES.get(item["label"], item["label"]), rectangle(item["coordinates"], centre=True))
                   for item in annotations]
        observations = []
        for item in row["observations"]:
            role = ROLE_NAMES.get(item["role"], item["role"])
            if role not in ROLES or item.get("confidence", 1) < confidence:
                continue
            observations.append((role, rectangle(item.get("hitRect", item)), item.get("hasHitRect", False)))
        totals.update(role for role, _ in targets)
        candidates = []
        for ai, (role, box) in enumerate(targets):
            for bi, (other_role, other_box, _) in enumerate(observations):
                if role == other_role and (iou := overlap(box, other_box)) >= min_iou:
                    candidates.append((iou, ai, bi))
        used_a, used_b = set(), set()
        for _, ai, bi in sorted(candidates, reverse=True):
            if ai in used_a or bi in used_b:
                continue
            used_a.add(ai)
            used_b.add(bi)
            role = targets[ai][0]
            hits[role] += 1
            if observations[bi][2]:
                actionable[role] += 1
        spurious.update(role for index, (role, _, _) in enumerate(observations) if index not in used_b)
    return totals, hits, actionable, spurious, timings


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
        totals, hits, actionable, spurious, timings = score(expected, observed, args.iou, args.confidence)
        print(f"{report.name} ({len(expected)} frames)")
        for role in ROLES:
            print(f"  {role:14} {hits[role]:3}/{totals[role]:3} matches, "
                  f"{actionable[role]:3} with hit geometry, {spurious[role]:3} unmatched")
        print(f"  total          {sum(hits.values())}/{sum(totals.values())} matches, "
              f"{sum(actionable.values())} with hit geometry, {sum(spurious.values())} unmatched")
        warm = sorted(timings[1:] or timings)
        print(f"  first {timings[0]:.1f} ms, warm median {statistics.median(warm):.1f} ms, "
              f"warm p95 {warm[round((len(warm)-1) * 0.95)]:.1f} ms")


if __name__ == "__main__":
    main()
