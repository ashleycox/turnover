#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fit a local, evidence-only Core ML verifier on grouped transition captures."""

import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
from time import perf_counter

import numpy as np
from PIL import Image
import torch
from torch import nn
from torch.utils.data import DataLoader, TensorDataset


SIDE = 64
PHASES = ("before", "focus", "hover", "after")
PAIRS = (("before", "focus", "focus"), ("focus", "hover", "hover"), ("hover", "after", "value"))
ROLES = ("background", "button", "checkBox", "radioButton", "popUpButton", "textField", "slider", "progressBar")
KINDS = ("decoration", "disabled", "enabled", "readOnly")
STATES = ("unknown", "unchecked", "checked", "mixed")
EFFECTS = ("unchanged", "focus", "hover", "value")
NAMES = ("role", "kind", "state", "effect")
CLASSES = (ROLES, KINDS, STATES, EFFECTS)
UNKNOWN = -100


def crop(image, box):
    x, y, width, height = box
    if not (0 <= x < x + width <= image.width and 0 <= y < y + height <= image.height):
        raise ValueError(f"out-of-bounds control rectangle {box} in {image.size}")
    cx, cy = x + width / 2, y + height / 2
    # Keep neighbouring pixels and preserve very thin rails without stretching single-glyph marks.
    crop_width, crop_height = max(28, width * 2), max(28, height * 2)
    left, top = max(0, round(cx - crop_width / 2)), max(0, round(cy - crop_height / 2))
    right, bottom = min(image.width, round(cx + crop_width / 2)), min(image.height, round(cy + crop_height / 2))
    region = image.crop((left, top, right, bottom))
    region.thumbnail((SIDE, SIDE), Image.Resampling.BILINEAR)
    padded = Image.new("RGB", (SIDE, SIDE), region.getpixel((0, 0)))
    padded.paste(region, ((SIDE - region.width) // 2, (SIDE - region.height) // 2))
    return np.asarray(padded)


def differences(before, after):
    diff = np.abs(before.astype(np.int16) - after.astype(np.int16))
    return float((diff.max(axis=2) >= 16).mean())


def state(frame, role):
    value = frame.get("value")
    return STATES.index(value) if role in ("checkBox", "radioButton") and value in STATES else UNKNOWN


def examples(manifests):
    groups, files, sequences = {}, {}, set()
    entries = {split: [] for split in ("train", "validation", "holdout")}
    records = {split: [] for split in entries}
    for manifest in manifests:
        content = json.loads(manifest.read_text())
        if content.get("version") != 1:
            raise ValueError(f"{manifest}: unsupported manifest version")
        for row in content["sequences"]:
            identity, family, session, split, role, kind = (
                row[key] for key in ("id", "family", "session", "split", "role", "kind")
            )
            if (family, session, identity) in sequences:
                raise ValueError(f"{manifest}: repeated sequence {identity}")
            sequences.add((family, session, identity))
            for key in (("family", family), ("session", session)):
                if groups.setdefault(key, split) != split:
                    raise ValueError(f"{manifest}: {key[0]} {key[1]} crosses splits")
            patches = {}
            for phase, frame in row["frames"].items():
                if phase not in PHASES:
                    raise ValueError(f"{manifest}: unrecognised phase {phase}")
                path = (manifest.parent / frame["image"]).resolve()
                with Image.open(path) as source:
                    image = source.convert("RGB")
                    digest = sha256(image.tobytes()).digest()
                    if files.setdefault(digest, split) != split:
                        raise ValueError(f"{path}: identical image crosses splits")
                    patches[phase] = crop(image, frame["rect"])
            pairs = [row for row in PAIRS if row[0] in patches and row[1] in patches]
            if not pairs and "before" in patches and "after" in patches:
                pairs.append(("before", "after", "value"))
            if not pairs and "before" in patches:
                pairs.append(("before", "before", None))
            for first, last, step in pairs:
                pair = np.concatenate((patches[first], patches[last]), axis=2).transpose(2, 0, 1)
                changed = differences(patches[first], patches[last])
                value_changed = row["frames"][first].get("value") != row["frames"][last].get("value")
                response = row.get("observedEffect", step if step != "value" or value_changed else "unchanged")
                if response is not None and response != "unchanged" and changed < 0.004:
                    response = "unchanged"
                label = (ROLES.index(role), KINDS.index(kind) if kind in KINDS else UNKNOWN,
                         state(row["frames"][last], role), EFFECTS.index(response) if response is not None else UNKNOWN)
                entries[split].append((pair, label))
                records[split].append((family, identity, last, changed, label))
    tensors = {}
    for split, rows in entries.items():
        if rows:
            pair, targets = zip(*rows)
            tensors[split] = TensorDataset(torch.from_numpy(np.stack(pair)), torch.tensor(targets))
    return tensors, records


def convolution(source, target):
    return nn.Sequential(nn.Conv2d(source, target, 3, 2, 1, bias=False), nn.BatchNorm2d(target), nn.ReLU())


class Verifier(nn.Module):
    def __init__(self):
        super().__init__()
        self.encode = nn.Sequential(convolution(3, 12), convolution(12, 20), convolution(20, 28),
                                    convolution(28, 36), nn.AvgPool2d(2), nn.Flatten(1))
        features = 36 * 4
        self.role = nn.Linear(features, len(ROLES))
        self.state = nn.Linear(features, len(STATES))
        self.pair = nn.Sequential(nn.Linear(features * 3, 64), nn.ReLU())
        self.kind = nn.Linear(64, len(KINDS))
        self.effect = nn.Linear(64, len(EFFECTS))

    def forward(self, pair):
        before = self.encode(pair[:, :3])
        after = self.encode(pair[:, 3:])
        evidence = self.pair(torch.cat((before, after, (after - before).abs()), dim=1))
        return self.role(after), self.kind(evidence), self.state(after), self.effect(evidence)


def weight_heads(targets, device):
    weights = []
    for index, labels in enumerate(CLASSES):
        column = targets[:, index]
        count = torch.bincount(column[column != UNKNOWN], minlength=len(labels)).to(device)
        weights.append((count.max().clamp_min(1) / count.clamp_min(1)).sqrt().clamp(max=5))
    return weights


def objective(logits, labels, weights):
    losses = []
    for index, (prediction, weight) in enumerate(zip(logits, weights)):
        column = labels[:, index]
        rows = nn.functional.cross_entropy(prediction, column, weight=weight, ignore_index=UNKNOWN, reduction="sum")
        losses.append(rows / column.ne(UNKNOWN).sum().clamp_min(1))
    return sum(losses)


def metrics(model, data, records, device, batch):
    hits = [Counter() for _ in NAMES]
    totals = [Counter() for _ in NAMES]
    effects = Counter()
    detailed = []
    with torch.inference_mode():
        for pairs, labels in DataLoader(data, batch_size=batch):
            guesses = torch.stack([head.argmax(dim=1).cpu() for head in model(pairs.to(device, dtype=torch.float32) / 255)], dim=1)
            for predicted, expected in zip(guesses.tolist(), labels.tolist()):
                family, identity, phase, difference, _ = records[len(detailed)]
                for index, (actual, target) in enumerate(zip(predicted, expected)):
                    if target == UNKNOWN:
                        continue
                    totals[index][CLASSES[index][target]] += 1
                    if actual == target:
                        hits[index][CLASSES[index][target]] += 1
                if expected[-1] != UNKNOWN:
                    actual, target = predicted[-1] != 0, expected[-1] != 0
                    effects["changed" if target else "unchanged"] += 1
                    effects["netTruePositive"] += actual and target
                    effects["netFalsePositive"] += actual and not target
                    effects["pixelTruePositive"] += difference >= 0.004 and target
                    effects["pixelFalsePositive"] += difference >= 0.004 and not target
                detailed.append({"family": family, "sequence": identity, "phase": phase,
                                 "changedPixelFraction": difference, "expected": expected, "predicted": predicted})
    report = {}
    for index, name in enumerate(NAMES):
        totals_for_head = totals[index]
        report[name] = {"matched": sum(hits[index].values()), "total": sum(totals_for_head.values()),
                        "perClass": {key: [hits[index][key], count] for key, count in sorted(totals_for_head.items())}}
    return {**report, "response": dict(effects)}, detailed


def export(model, path):
    import coremltools as ct

    example = torch.zeros((1, 6, SIDE, SIDE))
    traced = torch.jit.trace(model.cpu().eval(), example)
    package = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
                         inputs=[ct.TensorType(name="frames", shape=example.shape, dtype=np.float32)],
                         outputs=[ct.TensorType(name=name, dtype=np.float32) for name in NAMES])
    package.license = "GPL-3.0-or-later"
    package.author = "TurnOver contributors"
    package.short_description = "Local visual transition evidence for screen recognition research"
    package.user_defined_metadata["turnover.transition.labels"] = json.dumps(dict(zip(NAMES, CLASSES)))
    package.save(path)


def profile(path, samples, repeats):
    import coremltools as ct

    images = samples.tensors[0][: min(24, len(samples))].numpy().astype(np.float32) / 255
    profiles = {}
    for label, units in (("cpu", ct.ComputeUnit.CPU_ONLY), ("cpuAndNeuralEngine", ct.ComputeUnit.CPU_AND_NE)):
        model = ct.models.MLModel(str(path), compute_units=units)
        for image in images[:4]:
            model.predict({"frames": image[None]})
        times = []
        for _ in range(repeats):
            for image in images:
                started = perf_counter()
                model.predict({"frames": image[None]})
                times.append((perf_counter() - started) * 1000)
        profiles[label] = {"predictions": len(times),
                           "p50ms": float(np.quantile(times, 0.50)), "p95ms": float(np.quantile(times, 0.95))}
    return profiles


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("manifests", nargs="+", type=Path)
    parser.add_argument("--epochs", type=int, default=22)
    parser.add_argument("--batch", type=int, default=32)
    parser.add_argument("--profile-repeats", type=int, default=6)
    args = parser.parse_args()
    if args.epochs < 1 or args.batch < 1 or args.profile_repeats < 0:
        parser.error("epochs and batch must be positive, and profile repeats must be nonnegative")
    torch.manual_seed(2705)
    torch.set_num_threads(3)
    data, records = examples(args.manifests)
    if "train" not in data or "validation" not in data:
        parser.error("train and validation must contain independent sequences")
    args.output.mkdir(parents=True, exist_ok=False)
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    model = Verifier().to(device)
    train = DataLoader(data["train"], batch_size=args.batch, shuffle=True)
    weights = weight_heads(data["train"].tensors[1], device)
    validation = DataLoader(data["validation"], batch_size=args.batch)
    optimizer = torch.optim.AdamW(model.parameters(), lr=0.002)
    best = float("inf")
    for epoch in range(args.epochs):
        model.train()
        for pairs, labels in train:
            optimizer.zero_grad(set_to_none=True)
            logits = model(pairs.to(device, dtype=torch.float32) / 255)
            objective(logits, labels.to(device), weights).backward()
            optimizer.step()
        model.eval()
        with torch.inference_mode():
            value = torch.stack([objective(model(x.to(device, dtype=torch.float32) / 255), y.to(device), weights)
                                 for x, y in validation]).mean().item()
        print(f"{epoch + 1:2} validation loss {value:.4f}", flush=True)
        if value < best:
            best = value
            checkpoint = {key: value.detach().cpu().clone() for key, value in model.state_dict().items()}
    model.load_state_dict(checkpoint)
    reports = {}
    for split, dataset in data.items():
        reports[split], detail = metrics(model, dataset, records[split], device, args.batch)
        (args.output / f"{split}-predictions.json").write_text(json.dumps(detail, indent=2) + "\n")
    package = args.output / "ControlTransitions.mlpackage"
    export(model, package)
    if args.profile_repeats:
        reports["computeProfile"] = profile(package, data.get("holdout", data["validation"]), args.profile_repeats)
    (args.output / "metrics.json").write_text(json.dumps(reports, indent=2) + "\n")
    print(json.dumps(reports, indent=2), flush=True)


if __name__ == "__main__":
    main()
