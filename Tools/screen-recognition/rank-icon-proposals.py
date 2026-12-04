#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare fixed detector confidence with a contextual toolbar-proposal ranker."""

import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import subprocess

import numpy as np
from PIL import Image


TRAIN_SOURCES = (
    ("createml-controls-desktop-supplement/training", "macOS desktop"),
    ("wine/wine-more/grepwin-training", "Wine grepWin"),
)
GTK4 = "guest-toolkit-controls/data/gtk4-widgets/validation"
DESKTOP_HOLDOUTS = {"WinMerge", "Wine WinMerge", "Blender", "OrcaSlicer"}
TOOLKIT_SELECTION = "GTK4"
BOX_KEYS = ("x", "y", "width", "height")
CROP_SIZE = 48


def read(path):
    return json.loads(path.read_text())


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def xywh(annotation):
    x, y, w, h = (annotation[key] for key in BOX_KEYS)
    return [x - w / 2, y - h / 2, w, h]


def center(rect):
    x, y, w, h = rect
    return x + w / 2, y + h / 2


def contains(rect, point):
    x, y, w, h = rect
    return x <= point[0] < x + w and y <= point[1] < y + h


def iou(a, b):
    x, y, w, h = a
    u, v, r, s = b
    width = min(x + w, u + r) - max(x, u)
    height = min(y + h, v + s) - max(y, v)
    if width <= 0 or height <= 0:
        return 0
    shared = width * height
    return shared / (w * h + r * s - shared)


def compact(rect):
    width, height = rect[2:]
    return min(width, height) >= 8 and max(width, height) <= 2.8 * min(width, height)


def features(image, rect):
    """Sample both the glyph and surrounding chrome in proposal-relative coordinates."""
    cx, cy = center(rect)
    width = max(24, rect[2] * 2.8)
    height = max(24, rect[3] * 2.8)
    left, top = cx - width / 2, cy - height / 2
    crop = image.transform((CROP_SIZE, CROP_SIZE), Image.Transform.EXTENT,
                           (left, top, left + width, top + height), resample=Image.Resampling.BILINEAR)
    rgb = np.asarray(crop, dtype=np.float32) / 255
    grey = rgb @ np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
    dx = np.abs(grey[:, 1:] - grey[:, :-1])
    dy = np.abs(grey[1:, :] - grey[:-1, :])
    edge = np.pad(dx, ((0, 0), (0, 1))) + np.pad(dy, ((0, 1), (0, 0)))
    signals = []
    for rows, cols in ((slice(15, 33), slice(15, 33)),
                       (slice(0, 12), slice(10, 38)), (slice(36, 48), slice(10, 38)),
                       (slice(10, 38), slice(0, 12)), (slice(10, 38), slice(36, 48))):
        patch = grey[rows, cols]
        chroma = np.ptp(rgb[rows, cols], axis=2)
        edges = edge[rows, cols]
        signals.extend((patch.mean(), patch.std(), chroma.mean(), edges.mean(), (edges >= 0.13).mean()))
    # Measure structure around the proposed mark without using the detector's predicted role or confidence.
    top_bottom = (np.abs(grey[12:18, 12:36] - grey[30:36, 12:36][::-1])).mean()
    left_right = (np.abs(grey[12:36, 12:18] - grey[12:36, 30:36][:, ::-1])).mean()
    edge_columns = (dx[:, 13:18].mean() + dx[:, 29:34].mean()) / 2
    edge_rows = (dy[13:18, :].mean() + dy[29:34, :].mean()) / 2
    return [math.log2(rect[2] / rect[3]), top_bottom, left_right, edge_columns, edge_rows, *signals]


def reviewed_background_boxes(image):
    """Choose salient compact regions in an explicitly reviewed read-only image."""
    grey = np.asarray(image.convert("L"), dtype=np.float32) / 255
    candidates = []
    for side in (20, 32, 48):
        for y in range(0, image.height - side + 1, side // 2):
            for x in range(0, image.width - side + 1, side // 2):
                window = grey[y:y + side, x:x + side]
                edge = np.abs(np.diff(window, axis=0)).mean() + np.abs(np.diff(window, axis=1)).mean()
                if edge >= 0.025:
                    candidates.append((edge, [x, y, side, side]))
    selected = []
    for _, box in sorted(candidates, reverse=True):
        if not any(iou(box, other) > 0.15 for other in selected):
            selected.append(box)
        if len(selected) == 12:
            break
    return selected


def sources(folder, family):
    for entry in read(folder / "annotations.json"):
        path = folder / entry["imagefilename"]
        annotations = [(item["label"], xywh(item["coordinates"])) for item in entry["annotation"]]
        yield path, family, annotations


def transition_rows(path, family):
    for sequence in read(path)["sequences"]:
        row = sequence["frames"]["before"]
        # Enabled buttons in this fixture were exercised. Decorative copies and disabled widgets are explicit labels.
        if sequence["role"] == "button" and sequence["kind"] == "enabled":
            before, after = row.get("value"), sequence["frames"]["after"].get("value")
            if before != after:
                yield path.parent / row["image"], family, row["rect"], 1
        elif sequence["kind"] in ("decoration", "disabled"):
            yield path.parent / row["image"], family, row["rect"], 0


def train_samples(lab, sequences):
    rows = []
    provenance = {}
    for relative, family in TRAIN_SOURCES:
        for path, _, annotations in sources(lab / relative, family):
            with Image.open(path) as source:
                image = source.convert("RGB")
                boxes = [(box, int(role == "button")) for role, box in annotations
                         if compact(box) and role in ("button", "checkBox", "radioButton", "progressBar")]
                if not annotations:
                    boxes.extend((box, 0) for box in reviewed_background_boxes(image))
                for box, label in boxes:
                    rows.append((family, features(image, box), label))
            if boxes:
                provenance[str(path.relative_to(lab))] = digest(path)
    for path, family, box, label in transition_rows(sequences, "Qt6 transition"):
        with Image.open(path) as source:
            rows.append((family, features(source.convert("RGB"), box), label))
        provenance[str(path.relative_to(lab))] = digest(path)
    return rows, provenance


def stage_annotations(lab, directory, datasets):
    directory.mkdir()
    fixtures = []
    for relative, label in datasets:
        for path, family, annotations in sources(lab / relative, label):
            with Image.open(path) as source:
                width, height = source.size
            (directory / f"{path.stem}.png").symlink_to(path.resolve(strict=True))
            fixtures.append({"name": path.stem, "width": width, "height": height, "frameSource": "replay-1x",
                             "family": family, "pixelSize": [width, height], "source": str(path.relative_to(lab)),
                             "captureSHA256": digest(path), "targets": [
                                 {"id": f"{path.stem}-{i}", "role": role, "bounds": box}
                                 for i, (role, box) in enumerate(annotations)],
                             "exclusions": [] if annotations else [[0, 0, width, height]]})
    (directory / "fixtures.json").write_text(json.dumps(fixtures) + "\n")
    return directory, fixtures


def test_proposals(directory, fixtures, raw):
    by_name = {row["fixture"]: row for row in raw}
    samples = []
    for fixture in fixtures:
        name = fixture["name"]
        output = by_name[name]
        frame = output["geometry"]
        sx = frame["pixelWidth"] / frame["pointWidth"]
        sy = frame["pixelHeight"] / frame["pointHeight"]
        targets = fixture["targets"]
        with Image.open(directory / f"{name}.png") as source:
            image = source.convert("RGB")
            if image.size != tuple(fixture["pixelSize"]) or image.size != (frame["pixelWidth"], frame["pixelHeight"]):
                raise ValueError(f"{name} image geometry differs from the proposal frame")
            for proposal in output["observations"]:
                if proposal["role"] != "button" or not compact([proposal[key] for key in BOX_KEYS]):
                    continue
                box = [proposal[key] * (sx if i % 2 == 0 else sy) for i, key in enumerate(BOX_KEYS)]
                matches = [target for target in targets if iou(box, target["bounds"]) >= 0.35
                           and contains(target["bounds"], center(box))]
                positive = next((target["id"] for target in matches if target["role"] == "button"), None)
                negative = positive is None and (bool(matches) or any(contains(region, center(box)) for region in fixture["exclusions"]))
                samples.append({"frame": name, "family": fixture["family"], "box": box,
                                "confidence": proposal["confidence"], "features": features(image, box),
                                "match": positive, "reviewedNegative": negative})
    return samples


def logistic(matrix, labels, groups):
    mean, std = matrix.mean(axis=0), matrix.std(axis=0).clip(0.01)
    design = np.column_stack([(matrix - mean) / std, np.ones(len(matrix))])
    count = Counter(zip(groups, labels))
    weights = np.array([1 / count[(group, label)] for group, label in zip(groups, labels)])
    weights /= weights.sum()
    beta = np.zeros(design.shape[1])
    for _ in range(500):
        prediction = sigmoid(design @ beta)
        penalty = beta * 0.04
        penalty[-1] = 0
        beta -= 0.2 * (design.T @ (weights * (prediction - labels)) + penalty)
    return mean, std, beta


def sigmoid(value):
    return 1 / (1 + np.exp(-np.clip(value, -35, 35)))


def score(samples, weight, parameters):
    mean, std, beta = parameters
    for sample in samples:
        context = float(sigmoid((np.array(sample["features"]) - mean) / std @ beta[:-1] + beta[-1]))
        sample["context"] = context
        sample["score"] = (1 - weight) * sample["confidence"] + weight * context
    reviewed = [sample for sample in samples if sample["match"] or sample["reviewedNegative"]]
    reviewed.sort(key=lambda sample: sample["score"], reverse=True)
    hits = 0
    total = 0.0
    for index, sample in enumerate(reviewed, 1):
        if sample["match"]:
            hits += 1
            total += hits / index
    return total / hits if hits else 0


def at_budget(samples, budget):
    by_frame = {}
    for sample in samples:
        by_frame.setdefault(sample["frame"], []).append(sample)
    first = [row for candidates in by_frame.values() for row in sorted(
        candidates, key=lambda sample: sample["score"], reverse=True)[:budget]]
    return {"matchedTargets": len({sample["match"] for sample in first if sample["match"]}),
            "reviewedNegatives": sum(sample["reviewedNegative"] for sample in first),
            "unreviewed": sum(not sample["match"] and not sample["reviewedNegative"] for sample in first)}


def proposal_counts(samples):
    return {"positive": sum(bool(sample["match"]) for sample in samples),
            "reviewedNegative": sum(sample["reviewedNegative"] for sample in samples),
            "unreviewed": sum(not sample["match"] and not sample["reviewedNegative"] for sample in samples)}


def lines(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line]


def report(samples, weights, parameters):
    summary = {}
    for weight in weights:
        average_precision = score(samples, weight, parameters)
        summary[str(weight)] = {"reviewedAveragePrecision": average_precision,
                                "budgetsPerFrame": {str(n): at_budget(samples, n) for n in (2, 4, 8)}}
    return summary


def replay(probe, model, directory, destination):
    with destination.open("w") as output:
        subprocess.run([probe.resolve(), "--live-screen-fixtures", directory.resolve(),
                        "--control-model", model.resolve(), "--control-model-only",
                        "--control-model-tiles", "8", "--control-model-confidence", "0.30"],
                       check=True, stdout=output, timeout=180)
    return lines(destination)


def summarise(training, validation, heldout, real):
    groups, x, y = zip(*training)
    parameters = logistic(np.array(x), np.array(y), groups)
    pinned = (0.0, 0.25, 0.5, 0.75, 1.0)
    tuning = report(validation, pinned, parameters)
    # The raw detector remains a candidate. Early ties favour it.
    selected = max(pinned, key=lambda weight: tuning[str(weight)]["reviewedAveragePrecision"])
    results = {"rankedRole": "button", "trainedFeatures": len(x[0]),
               "trainingCounts": {family: {str(label): sum(a == family and b == label for a, b in zip(groups, y))
                                            for label in (0, 1)} for family in sorted(set(groups))},
               "selectedContextWeight": selected, "gtk4Selection": tuning}
    for scope in ("full", "crop"):
        names = {item["name"] for item in heldout if item["variant"] == scope}
        scope_samples = [sample for sample in real if sample["frame"] in names]
        results[f"heldout_{scope}"] = {"proposalCounts": proposal_counts(scope_samples), "allAnnotatedButtons": sum(
            target["role"] == "button" for item in heldout if item["name"] in names for target in item["targets"]),
            "byFamily": {family: report([sample for sample in scope_samples if sample["family"] == family],
                                        sorted({0.0, selected, 1.0}), parameters)
                         for family in sorted({item["family"] for item in heldout})},
            "ranking": report(scope_samples, sorted({0.0, selected, 1.0}), parameters)}
    return results, parameters


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lab", type=Path)
    parser.add_argument("qt_sequences", type=Path)
    parser.add_argument("probe", type=Path)
    parser.add_argument("model", type=Path)
    parser.add_argument("heldout_fixtures", type=Path)
    parser.add_argument("heldout_raw", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    training, provenance = train_samples(args.lab, args.qt_sequences)
    directory, fixtures = stage_annotations(args.lab, args.output / "gtk4", [(GTK4, TOOLKIT_SELECTION)])
    validation = test_proposals(directory, fixtures, replay(args.probe, args.model, directory, args.output / "gtk4-raw.jsonl"))
    mine_directory, mine_fixtures = stage_annotations(args.lab, args.output / "training-proposals", TRAIN_SOURCES)
    mine_raw = replay(args.probe, args.model, mine_directory, args.output / "training-raw.jsonl")
    emitted = test_proposals(mine_directory, mine_fixtures, mine_raw)
    mined = [(sample["family"], sample["features"], int(bool(sample["match"])))
             for sample in emitted if sample["match"] or sample["reviewedNegative"]]
    heldout = [item for item in read(args.heldout_fixtures / "targets.json")
               if item["family"] in DESKTOP_HOLDOUTS and item["split"] == "held-out"
               and (item["variant"] == "crop" or item["frameSource"] == "assumed-2x")]
    if len({item["family"] for item in heldout}) != 3:
        raise ValueError("the replay needs all three held-out desktop families")
    independent = {item["captureSHA256"] for item in heldout + fixtures}
    if independent.intersection([*provenance.values(), *(item["captureSHA256"] for item in mine_fixtures)]):
        raise ValueError("the same capture bytes appeared in training and evaluation")
    real = test_proposals(args.heldout_fixtures, heldout, lines(args.heldout_raw))
    results = {"validationProposalCounts": proposal_counts(validation),
               "trainedOnEmittedProposals": {str(label): sum(sample[2] == label for sample in mined) for label in (0, 1)}}
    for name, examples in [("reviewed", training), ("withMinedProposals", training + mined)]:
        results[name], parameters = summarise(examples, validation, heldout, real)
        np.savez(args.output / f"ranker-{name}.npz", mean=parameters[0], std=parameters[1], beta=parameters[2])
    results["trainingImages"] = provenance | {item["source"]: item["captureSHA256"] for item in mine_fixtures}
    (args.output / "report.json").write_text(json.dumps(results, indent=2) + "\n")
    del results["trainingImages"]
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
