#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fit and replay a compact visible check-state model on independently located controls."""

import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import random
import time

import numpy as np
from PIL import Image, ImageEnhance, ImageOps
import torch
from torch import nn
from torch.utils.data import DataLoader, TensorDataset, WeightedRandomSampler


SIDE = 48
TOGGLES = {"checkBox", "radioButton"}


@dataclass(frozen=True)
class State:
    path: Path
    role: str
    rect: tuple
    checked: bool
    group: str
    key: str


def checked(value):
    if value in (True, "true", "checked", "on", "1"):
        return True
    if value in (False, "false", "unchecked", "off", "0"):
        return False
    return None


def recorded(path):
    for sequence in json.loads(path.read_text())["sequences"]:
        if sequence["role"] not in TOGGLES or sequence["kind"] == "decoration":
            continue
        for phase, frame in sequence["frames"].items():
            if phase in ("before", "after") and (value := checked(frame.get("value"))) is not None:
                yield State(path.parent / frame["image"], sequence["role"], tuple(frame["rect"]), value,
                            sequence["family"], f"{sequence['id']}/{phase}")


def desktop(path):
    for row in json.loads(path.read_text())["captures"]:
        for index, item in enumerate(row["targets"]):
            if item["role"] in TOGGLES and type(item.get("checked")) is bool:
                x, y, w, h = item["bounds"]
                # AT-SPI's LTR labelled control often includes the entire text cell. Only its leading mark can encode the state.
                width = min(w, round(h * 1.15)) if w > h * 1.65 else w
                yield State(path.parent / row["image"], item["role"], (x, y, width, h), item["checked"],
                            row["family"], f"{row['observation']}/{index}")


def reviewed(path):
    capture = json.loads(path.read_text())
    for item in capture["targets"]:
        state = item.get("state", {})
        if item["role"] in TOGGLES and type(state.get("checked")) is bool:
            yield State(Path(capture["source"]), item["role"], tuple(item["bounds"]), state["checked"],
                        capture["application"], item["id"])


def crop(frame, rect, rng=None):
    x, y, w, h = rect
    radius = max(w, h) * (rng.uniform(0.59, 0.74) if rng else 0.64)
    cx, cy = x + w / 2, y + h / 2
    if rng:
        cx, cy = cx + w * rng.uniform(-0.10, 0.10), cy + h * rng.uniform(-0.10, 0.10)
    patch = frame.crop((round(cx - radius), round(cy - radius), round(cx + radius), round(cy + radius)))
    if rng:
        if rng.random() < 0.35:
            patch = ImageOps.invert(patch)
        patch = ImageEnhance.Color(patch).enhance(rng.uniform(0.0, 1.15))
        patch = ImageEnhance.Contrast(patch).enhance(rng.uniform(0.80, 1.25))
    return patch.resize((SIDE, SIDE), Image.Resampling.BILINEAR)


def stage(items, split, catalog, *, copies=1):
    rng = random.Random(1138)
    pixels = []
    labels = []
    owners = []
    by_source = defaultdict(list)
    for item in items:
        by_source[item.path.resolve(strict=True)].append(item)
    for source, states in by_source.items():
        with Image.open(source) as image:
            frame = image.convert("RGB")
        key = hashlib.sha256(frame.tobytes()).digest()
        if catalog.setdefault(key, split) != split:
            raise ValueError(f"same raster used in more than one split: {source}")
        for state in states:
            for index in range(copies):
                pixels.append(np.asarray(crop(frame, state.rect, rng if index else None)).transpose(2, 0, 1))
                labels.append(float(state.checked))
                owners.append(state)
    if not pixels:
        raise ValueError(f"no check states supplied for {split}")
    return TensorDataset(torch.from_numpy(np.stack(pixels)), torch.tensor(labels)), owners


class CheckState(nn.Module):
    def __init__(self):
        super().__init__()
        self.features = nn.Sequential(nn.Conv2d(3, 12, 3, stride=2, padding=1), nn.ReLU(),
                                      nn.Conv2d(12, 20, 3, stride=2, padding=1), nn.ReLU(),
                                      nn.Conv2d(20, 24, 3, stride=2, padding=1), nn.ReLU(),
                                      nn.AvgPool2d(2), nn.Flatten())
        self.classifier = nn.Linear(24 * 3 * 3, 1)

    def forward(self, image):
        return self.classifier(self.features(image)).squeeze(1)


def export(model, path):
    import coremltools as ct

    wrapped = nn.Sequential(model.cpu().eval(), nn.Sigmoid())
    tensor = torch.zeros(1, 3, SIDE, SIDE)
    program = ct.convert(torch.jit.trace(wrapped, tensor), convert_to="mlprogram", skip_model_load=True,
                         minimum_deployment_target=ct.target.macOS14,
                         inputs=[ct.ImageType(name="image", shape=tensor.shape, scale=1 / 255)],
                         outputs=[ct.TensorType(name="checked", dtype=np.float32)])
    program.short_description = "Checked-state research for independently located marks"
    program.author = "TurnOver contributors"
    program.license = "GPL-3.0-or-later"
    program.save(str(path))


def replay(path, dataset, states):
    import coremltools as ct

    image = Image.fromarray(dataset[0][0].permute(1, 2, 0).numpy())
    groups = {}
    timings = {}
    for unit in (ct.ComputeUnit.CPU_ONLY, ct.ComputeUnit.CPU_AND_NE):
        runtime = ct.models.MLModel(str(path), compute_units=unit)
        for _ in range(12):
            runtime.predict({"image": image})
        times = []
        for _ in range(150):
            start = time.perf_counter()
            runtime.predict({"image": image})
            times.append((time.perf_counter() - start) * 1000)
        timings[unit.name] = dict(zip(("p50Ms", "p95Ms"), np.quantile(times, (0.50, 0.95)).tolist()))
    individual = []
    for (pixels, _), item in zip(dataset, states):
        value = runtime.predict({"image": Image.fromarray(pixels.permute(1, 2, 0).numpy())})["checked"].item()
        stats = groups.setdefault(item.group, Counter())
        stats["targets"] += 1
        stats["correct"] += (value >= 0.5) == item.checked
        stats["confirmedWrong"] += (value >= 0.75 and not item.checked) or (value <= 0.25 and item.checked)
        stats["confirmedCorrect"] += (value >= 0.75 and item.checked) or (value <= 0.25 and not item.checked)
        stats["abstained"] += 0.25 < value < 0.75
        individual.append({"group": item.group, "id": item.key, "file": str(item.path), "role": item.role,
                           "box": item.rect, "expected": item.checked, "probability": round(value, 6)})
    return {"states": groups, "timings": timings, "predictions": individual}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("training", type=Path, help="recorded native transition manifest")
    parser.add_argument("selection", type=Path, help="independent toolkit transition manifest")
    parser.add_argument("holdout", type=Path, help="recorded real desktop transition manifest")
    parser.add_argument("output", type=Path)
    parser.add_argument("--desktop", type=Path, help="additional native desktop AT-SPI checked states")
    parser.add_argument("--reviewed", type=Path, action="append", default=[])
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    torch.manual_seed(504)
    torch.set_num_threads(2)
    train = list(recorded(args.training))
    if args.desktop:
        train += list(desktop(args.desktop))
    validation = list(recorded(args.selection))
    holdout = list(recorded(args.holdout))
    holdout += [item for capture in args.reviewed for item in reviewed(capture)]
    families = [{item.group for item in split} for split in (train, validation, holdout)]
    if any(first & second for index, first in enumerate(families) for second in families[index + 1:]):
        raise ValueError("app or toolkit family crosses data splits")
    catalog = {}
    training, _ = stage(train, "training", catalog, copies=5)
    selection, _ = stage(validation, "selection", catalog)
    audit, owners = stage(holdout, "holdout", catalog)
    print(f"{len(training)} training crops ({len(train)} state receipts), {len(selection)} selection, {len(audit)} holdout", flush=True)
    groups = Counter(training.tensors[1].tolist())
    sampler = WeightedRandomSampler([1 / groups[label] for label in training.tensors[1].tolist()], len(training))
    device = torch.device("cpu")
    model = CheckState().to(device)
    objective = nn.BCEWithLogitsLoss()
    optimizer = torch.optim.AdamW(model.parameters(), lr=0.002)
    checkpoints = args.output / "weights.pt"
    best = float("inf")
    for _ in range(15):
        for images, states in DataLoader(training, batch_size=48, sampler=sampler):
            optimizer.zero_grad(set_to_none=True)
            loss = objective(model(images.to(device, dtype=torch.float32) / 255), states.to(device))
            loss.backward()
            optimizer.step()
        with torch.inference_mode():
            pixels, states = selection.tensors
            loss = objective(model(pixels.to(device, dtype=torch.float32) / 255), states.to(device)).item()
        if loss < best:
            best = loss
            torch.save(model.state_dict(), checkpoints)
    model.load_state_dict(torch.load(checkpoints, map_location="cpu", weights_only=True))
    package = args.output / "CheckState.mlpackage"
    export(model, package)
    report = replay(package, audit, owners)
    (args.output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({key: report[key] for key in ("states", "timings")}, indent=2), flush=True)


if __name__ == "__main__":
    main()
