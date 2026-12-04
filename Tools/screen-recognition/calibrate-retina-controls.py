#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Select a proposal threshold before replaying the frozen holdout, then export role and box heads."""

import argparse
import importlib.util
import json
import math
from pathlib import Path
import subprocess
import sys

from PIL import Image
import torch


def module(name, file):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(file))
    imported = importlib.util.module_from_spec(spec)
    sys.modules[name] = imported
    spec.loader.exec_module(imported)
    return imported


def stage(lab, output, trainer, additional):
    folder = output / "selection"
    folder.mkdir()
    result = []
    for directory, family, limit in trainer.DENSE_SELECTION:
        for recorded in trainer.annotations(lab, directory, family, limit=limit, dense=True):
            with Image.open(recorded.path) as picture:
                w, h = picture.size
            name = recorded.path.stem
            (folder / (name + ".png")).symlink_to(recorded.path.resolve(strict=True))
            result.append({"name": name, "width": w, "height": h, "frameSource": "assumed-1x", "pixelSize": [w, h],
                           "targets": [{"role": mark.role if mark.role != "textField" else "editableText",
                                        "bounds": list(mark.box)} for mark in recorded.marks],
                           "exclusions": [] if recorded.marks else [[0, 0, w, h]]})
    if additional is not None:
        for capture in trainer.capture_training(additional, set(), native_tiles=True):
            with Image.open(capture.path) as picture:
                w, h = picture.size
            name = f"desktop-{capture.path.stem}"
            (folder / (name + ".png")).symlink_to(capture.path.resolve(strict=True))
            result.append({"name": name, "width": w, "height": h, "frameSource": "assumed-1x", "pixelSize": [w, h],
                           "targets": [{"role": mark.role if mark.role != "textField" else "editableText",
                                        "bounds": list(mark.box)} for mark in capture.marks if mark.role],
                           "exclusions": [list(mark.box) for mark in capture.marks if not mark.role]})
    (folder / "fixtures.json").write_text(json.dumps(result) + "\n")
    return folder, result


def replay(probe, folder, model, threshold, destination):
    with destination.open("w") as stream:
        subprocess.run([probe.resolve(), "--live-screen-fixtures", folder.resolve(), "--control-model", model.resolve(),
                        "--control-model-only", "--control-model-tiles", "8", "--control-model-confidence", str(threshold)],
                       check=True, stdout=stream, timeout=240)
    return {item["fixture"]: item for line in destination.read_text().splitlines() if line.startswith("{")
            for item in [json.loads(line)]}


def counts(detector, fixtures, threshold, comparison, benchmark, role=None):
    aggregate = {"roles": 0, "proposals": 0, "knownNegatives": 0}
    for frame in fixtures:
        row = detector[frame["name"]]
        predictions = [item for item in row["observations"] if item.get("confidence", 0) >= threshold
                       and (role is None or item["role"] == role)]
        matches, extra = comparison.matched_boxes(frame, {**row, "observations": predictions}, benchmark)
        aggregate["roles"] += len(matches)
        aggregate["proposals"] += extra["proposals"]
        aggregate["knownNegatives"] += extra["reviewedExclusion"] + extra["reviewedWrongRole"]
    return aggregate


def logit(value):
    return math.log(value / (1 - value))


def select_threshold(base, candidate, fixtures, comparison, benchmark, role=None):
    baseline = counts(base, fixtures, 0.35, comparison, benchmark, role)
    sweep = {round(cutoff / 100, 2): counts(candidate, fixtures, cutoff / 100, comparison, benchmark, role)
             for cutoff in range(35, 96, 2)}
    viable = [threshold for threshold, result in sweep.items() if result["knownNegatives"] <= baseline["knownNegatives"]
              and result["proposals"] <= baseline["proposals"]]
    winner = max(viable, key=lambda threshold: (sweep[threshold]["roles"], -threshold)) if viable else None
    return baseline, sweep, winner


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lab", type=Path)
    parser.add_argument("probe", type=Path)
    parser.add_argument("bundled", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("candidate_weights", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--desktop-selection", type=Path)
    parser.add_argument("--per-role", action="store_true", help="also export separate confidence offsets by proposal role")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    trainer = module("train_retina_controls", "train-retina-controls.py")
    comparison = module("compare_retina_detectors", "compare-retina-detectors.py")
    benchmark = comparison.benchmark()
    folder, fixtures = stage(args.lab, args.output, trainer, args.desktop_selection)
    base = replay(args.probe, folder, args.bundled, 0.35, args.output / "baseline.jsonl")
    candidate = replay(args.probe, folder, args.candidate, 0.30, args.output / "candidate.jsonl")
    baseline, sweep, winner = select_threshold(base, candidate, fixtures, comparison, benchmark)
    adjustment = logit(0.35) - logit(winner) if winner is not None else None
    summary = {"bundled": baseline, "candidate": sweep, "selected": winner, "logitAdjustment": adjustment}
    (args.output / "calibration.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(json.dumps(summary, indent=2), flush=True)
    trainer.GRID = 64
    model = trainer.BundledControls().eval()
    model.load_state_dict(torch.load(args.candidate_weights, map_location="cpu", weights_only=True))
    trainer.export(model, args.output / "WarmControls.mlpackage", proposals_only=True)
    if args.per_role:
        role_summary = {}
        offsets = []
        for name in trainer.ROLES:
            role = "editableText" if name == "textField" else name
            before, table, cutoff = select_threshold(base, candidate, fixtures, comparison, benchmark, role)
            # The strict cutoff suppresses a class when selection cannot justify a usable threshold.
            offsets.append(logit(0.35) - logit(cutoff if cutoff is not None else 0.99))
            role_summary[role] = {"baseline": before, "selected": cutoff, "candidate": table.get(cutoff)}
        (args.output / "role-calibration.json").write_text(json.dumps(role_summary, indent=2) + "\n")
        with torch.no_grad():
            model.heatmap.bias.add_(torch.tensor(offsets))
        trainer.export(model, args.output / "RoleCalibratedControls.mlpackage", proposals_only=True)
        buttons = role_summary["button"]
        if buttons["candidate"] and buttons["candidate"]["roles"] > buttons["baseline"]["roles"]:
            with torch.no_grad():
                for channel, role in enumerate(trainer.ROLES):
                    if role != "button":
                        model.heatmap.bias[channel] = -40
            trainer.export(model, args.output / "ButtonSpecialist.mlpackage", proposals_only=True)
        model.load_state_dict(torch.load(args.candidate_weights, map_location="cpu", weights_only=True))
    if adjustment is not None:
        with torch.no_grad():
            model.heatmap.bias.add_(adjustment)
        trainer.export(model, args.output / "CalibratedControls.mlpackage", proposals_only=True)


if __name__ == "__main__":
    main()
