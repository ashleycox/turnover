#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Train a small multiscale detector with explicit UI attribute supervision."""

import argparse
from collections import Counter, defaultdict
import copy
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import random
import time

import numpy as np
from PIL import Image, ImageEnhance
import torch
from torch import nn
from torch.utils.data import DataLoader, TensorDataset, WeightedRandomSampler

SIDE = 256
GRID = 128
ROLES = ("button", "checkBox", "radioButton", "popUpButton", "textField", "slider", "progressBar")
ATTRIBUTES = ("checked", "interactionEvidence")
DENSE_TRAINING = (
    ("custom-controls/synthetic-train", "Generated panels", 300),
    ("custom-controls/appkit-training", "AppKit fixture", 128),
    ("guest-toolkit-controls/data/qt6-widgets/training", "Qt6", None),
)
DESKTOP_TRAINING = (
    ("createml-controls-desktop-supplement/training", "Audacity and OpenSCAD", ()),
    ("wine/wine-more/grepwin-training", "Wine grepWin", ()),
    ("createml-controls-v1/training", "Wine Notepad++ and 7-Zip", ("notepad-plus-plus-", "seven-zip-")),
    ("createml-controls-wine-supplement/training", "Wine Audacity", ()),
)
DENSE_SELECTION = (
    ("guest-toolkit-controls/data/gtk4-widgets/validation", "GTK4", None),
    ("guest-toolkit-controls/data/mousepad-gtk3-app/validation", "Mousepad", None),
    ("guest-toolkit-controls/data/galculator-gtk3-app/validation", "Galculator", None),
    ("guest-toolkit-controls/data/xarchiver-gtk3-app/validation", "Xarchiver", None),
)


@dataclass(frozen=True)
class Mark:
    role: str
    box: tuple
    checked: float | None = None
    interacted: float | None = None


@dataclass
class Screen:
    path: Path
    family: str
    dense: bool
    marks: list[Mark]
    native_tile: bool = False


class DataCatalog:
    def __init__(self):
        self.source_splits = {}
        self.pixel_splits = {}
        self.pixel_digests = {}

    def claim(self, path, split):
        path = path.resolve(strict=True)
        actual = self.source_splits.setdefault(path, split)
        if actual != split:
            raise ValueError(f"{path}: source crosses {actual} and {split}")
        if path in self.pixel_digests:
            return
        with Image.open(path) as source:
            image = source.convert("RGB")
            digest = hashlib.sha256(f"{image.width}×{image.height}:".encode() + image.tobytes()).hexdigest()
        previous = self.pixel_splits.setdefault(digest, split)
        if previous != split:
            raise ValueError(f"{path}: identical raster in {previous} and {split}")
        self.pixel_digests[path] = digest


def capture_training(manifest, heldout_families, *, native_tiles=False):
    for capture in rows(manifest)["captures"]:
        family = capture["family"]
        if family.casefold() in heldout_families:
            raise ValueError(f"{family} is reserved for evaluation")
        path = manifest.parent / capture["image"]
        with path.open("rb") as file:
            if hashlib.file_digest(file, "sha256").hexdigest() != capture["sha256"]:
                raise ValueError(f"{path}: training capture bytes changed")
        # Unannotated pixels stay unknown. Positive interaction evidence requires a recorded action receipt.
        marks = []
        for item in capture["targets"]:
            if item["role"] not in ROLES:
                continue
            evidence = 0.0 if item.get("disabled") else 1.0 if item.get("interactionObserved") is True else None
            marks.append(Mark(item["role"], tuple(item["bounds"]), item.get("checked"), evidence))
        marks += [Mark("", tuple(region)) for region in capture.get("exclusions", [])]
        if marks:
            yield Screen(path, family, False, marks, native_tile=native_tiles)


def rows(path):
    return json.loads(path.read_text())


def annotations(lab, directory, family, *, limit=None, allowed=(), dense):
    folder = lab / directory
    records = rows(folder / "annotations.json")
    if limit is not None:
        records = [records[index] for index in range(0, len(records), max(1, len(records) // limit))][:limit]
    for row in records:
        name = row["imagefilename"]
        if allowed and not name.startswith(allowed):
            continue
        marks = []
        for item in row["annotation"]:
            if item["label"] not in ROLES:
                continue
            rect = item["coordinates"]
            width, height = rect["width"], rect["height"]
            marks.append(Mark(item["label"], (rect["x"] - width / 2, rect["y"] - height / 2, width, height)))
        yield Screen(folder / name, family, dense or not marks, marks)


def checked_state(role, value):
    if role not in ("checkBox", "radioButton"):
        return None
    if value in (1, "1", "checked", "on", True):
        return 1.0
    if value in (0, "0", "unchecked", "off", False):
        return 0.0
    return None


def transitions(path, expected_split):
    groups = defaultdict(list)
    for item in rows(path)["sequences"]:
        if item["split"] != expected_split:
            raise ValueError(f"{path}: unexpected split {item['split']}")
        panel = item.get("panel") or item["id"].rsplit("-", 1)[0]
        groups[(item["family"], item["session"], panel)].append(item)
    for (family, _, _), group in sorted(groups.items()):
        # Geometry is common to the panel. Recorded values belong to their own before/after pair because toggling
        # a radio button can also change an earlier control in the same group.
        shared = [Mark(item["role"], tuple(item["frames"]["before"]["rect"])) for item in group]
        for item in group:
            role = item["role"]
            before, after = (item["frames"][phase] for phase in ("before", "after"))
            action = item["kind"]
            evidence = 0.0 if action in ("disabled", "decoration", "readOnly") else None
            if action == "enabled" and before.get("value") != after.get("value"):
                evidence = 1.0
            mark = Mark(role, tuple(before["rect"]), checked_state(role, before.get("value")), evidence)
            others = [other for other in shared if other.box != mark.box]
            if mark.checked is not None or evidence is not None:
                yield Screen(path.parent / before["image"], family, True, [*others, mark])
            if role in ("checkBox", "radioButton") and mark.checked is not None and before.get("value") != after.get("value"):
                changed = Mark(role, tuple(after["rect"]), checked_state(role, after.get("value")), evidence)
                yield Screen(path.parent / after["image"], family, True, [*others, changed])


def corners(mark):
    left, top, width, height = mark.box
    return left, top, left + width, top + height


def crop_at(image, mark, side, rng):
    left, top, width, height = mark.box
    width_px, height_px = min(image.width, side), min(image.height, side)
    x = round(left + width / 2 - width_px / 2 + width_px * rng.uniform(-0.15, 0.15))
    y = round(top + height / 2 - height_px / 2 + height_px * rng.uniform(-0.15, 0.15))
    x, y = max(0, min(x, image.width - width_px)), max(0, min(y, image.height - height_px))
    return x, y, x + width_px, y + height_px


def mark_crop(mark, crop):
    left, top, right, bottom = corners(mark)
    if left < crop[0] or top < crop[1] or right > crop[2] or bottom > crop[3]:
        return None
    return Mark(mark.role, (left - crop[0], top - crop[1], right - left, bottom - top), mark.checked, mark.interacted)


def encode(image, marks, dense, scale, rng):
    w, h = (max(8, round(dimension * scale)) for dimension in image.size)
    side = max(280, w, h)
    left, top = (side - w) // 2, (side - h) // 2
    scaled = image.resize((w, h), Image.Resampling.BILINEAR) if image.size != (w, h) else image
    if rng is not None:
        scaled = ImageEnhance.Contrast(scaled).enhance(rng.uniform(0.80, 1.24))
        scaled = ImageEnhance.Brightness(scaled).enhance(rng.uniform(0.84, 1.16))
    padded = Image.new("RGB", (side, side), scaled.getpixel((0, 0)))
    padded.paste(scaled, (left, top))
    pixels = np.asarray(padded.resize((SIDE, SIDE), Image.Resampling.BILINEAR)).transpose(2, 0, 1)
    heatmap = np.zeros((len(ROLES), GRID, GRID), dtype=np.float16)
    boxes = np.zeros((4, GRID, GRID), dtype=np.float16)
    attributes = np.full((len(ATTRIBUTES), GRID, GRID), -1, dtype=np.int8)
    known = np.full((1, GRID, GRID), dense, dtype=np.uint8)
    hit = np.zeros((1, GRID, GRID), dtype=np.uint8)
    sx, sy = w * GRID / (image.width * side), h * GRID / (image.height * side)
    for mark in sorted(marks, key=lambda mark: mark.box[2] * mark.box[3], reverse=True):
        x, y, width, height = mark.box
        width, height = width * sx, height * sy
        if min(width, height) < 1:
            continue
        x = x * sx + left * GRID / side + width / 2
        y = y * sy + top * GRID / side + height / 2
        if not 0 <= x < GRID or not 0 <= y < GRID:
            continue
        cx, cy = int(x), int(y)
        if mark.role in ROLES:
            role = ROLES.index(mark.role)
            rx, ry = max(1, min(9, int(width * 0.20))), max(1, min(6, int(height * 0.20)))
            l, r, t, b = max(0, cx - rx), min(GRID, cx + rx + 1), max(0, cy - ry), min(GRID, cy + ry + 1)
            yy, xx = np.ogrid[t:b, l:r]
            gain = np.exp(-3.8 * (((xx - cx) / rx) ** 2 + ((yy - cy) / ry) ** 2))
            heatmap[role, t:b, l:r] = np.maximum(heatmap[role, t:b, l:r], gain)
            boxes[:, cy, cx] = (x - cx, y - cy, math.log(width), math.log(height))
            hit[:, cy, cx] = 1
        if not dense:
            # Mark distant pixels in a partially annotated real window as unknown. Only the reviewed control's
            # immediate neighbourhood supplies negatives. Explicit read-only captures use a dense background.
            l, r = max(0, int(x - width / 2 - 3)), min(GRID, math.ceil(x + width / 2 + 3))
            t, b = max(0, int(y - height / 2 - 3)), min(GRID, math.ceil(y + height / 2 + 3))
            known[:, t:b, l:r] = 1
        for channel, value in enumerate((mark.checked, mark.interacted)):
            if value is not None:
                attributes[channel, cy, cx] = round(value)
    return pixels, heatmap, boxes, attributes, known, hit


def prepare(screens, split, catalog, *, quick=False):
    rng = random.Random(1471 if split == "train" else 2441)
    samples = []
    composition = []
    stats = Counter()
    for screen in screens:
        catalog.claim(screen.path, split)
        with Image.open(screen.path) as source:
            image = source.convert("RGB")
        variants = [((0, 0, image.width, image.height), 1.)]
        if split == "train" and not quick and screen.family not in ("Generated panels", "AppKit fixture"):
            # Include both a native-scale tile and a scale perturbation to learn small glyphs in dense chrome.
            # Some reviewed blank regions are busy, so keep copies of both full and detail negative examples.
            if not screen.marks:
                half = min(image.width, image.height) / 2
                k = round(half)
                if k >= 48:
                    variants.append(((0, 0, min(image.width, 3 * k), min(image.height, 2 * k)), 1.3))
            else:
                small = [mark for mark in screen.marks if mark.role in ROLES and max(mark.box[2:]) < 115]
                candidates = rng.sample(small, min(1 if screen.native_tile else 2, len(small)))
                for index, mark in enumerate(candidates):
                    side = (184, 336, 540)[(stats[screen.family] + index) % 3]
                    variants.append((crop_at(image, mark, side, rng), rng.choice((0.72, 0.91, 1.2, 1.65))))
        for crop, scale in variants:
            marks = [translated for mark in screen.marks if (translated := mark_crop(mark, crop)) is not None]
            if not marks and screen.marks:
                continue
            full = crop == (0, 0, image.width, image.height)
            local = image if full else image.crop(crop)
            samples.append(encode(local, marks, screen.dense and (full or not screen.marks), scale,
                                  rng if split == "train" else None))
            composition.append(screen.family)
            stats[screen.family] += 1
    print(f"{split}: {dict(sorted(stats.items()))}", flush=True)
    return TensorDataset(*(torch.from_numpy(np.stack(column)) for column in zip(*samples))), stats, composition


def conv(source, target, kernel=3, stride=1, groups=1):
    return nn.Sequential(nn.Conv2d(source, target, kernel, stride, kernel // 2, groups=groups, bias=False),
                         nn.BatchNorm2d(target), nn.ReLU())


def depthwise(source, target, stride=1):
    return nn.Sequential(conv(source, source, stride=stride, groups=source), conv(source, target, kernel=1))


class RetinaControls(nn.Module):
    def __init__(self, wide=False):
        super().__init__()
        shallow, fine, medium, coarse, context = (24, 32, 48, 64, 80) if wide else (20, 24, 32, 48, 64)
        block = conv if wide else depthwise
        self.s2 = nn.Sequential(conv(3, shallow, stride=2), depthwise(shallow, fine))
        self.s4 = nn.Sequential(block(fine, medium, stride=2), block(medium, medium))
        self.s8 = nn.Sequential(block(medium, coarse, stride=2), block(coarse, coarse))
        self.s16 = nn.Sequential(block(coarse, context, stride=2), depthwise(context, context), depthwise(context, context))
        self.lateral16 = conv(context, medium, kernel=1)
        self.lateral8 = conv(coarse, medium, kernel=1)
        self.lateral4 = conv(medium, fine, kernel=1)
        self.from8 = depthwise(medium, fine)
        self.from4 = depthwise(fine, fine)
        self.merge = nn.Sequential(depthwise(fine, medium), depthwise(medium, medium))
        self.heatmap = nn.Conv2d(medium, len(ROLES), 1)
        self.boxes = nn.Conv2d(medium, 4, 1)
        self.attributes = nn.Conv2d(medium, len(ATTRIBUTES), 1)
        nn.init.constant_(self.heatmap.bias, -3.6)

    def forward(self, image):
        feature2 = self.s2(image)
        feature4 = self.s4(feature2)
        feature8 = self.s8(feature4)
        feature16 = self.s16(feature8)
        context8 = self.lateral8(feature8) + nn.functional.interpolate(self.lateral16(feature16), scale_factor=2, mode="nearest")
        context4 = self.lateral4(feature4) + nn.functional.interpolate(self.from8(context8), scale_factor=2, mode="nearest")
        context2 = feature2 + nn.functional.interpolate(self.from4(context4), scale_factor=2, mode="nearest")
        context = self.merge(context2)
        return self.heatmap(context), self.boxes(context), self.attributes(context)


class BundledControls(nn.Module):
    """The shipped detector graph after Core ML folds its normalisation layers into each convolution."""

    def __init__(self):
        super().__init__()

        def fused(source, target, stride=1):
            return nn.Sequential(nn.Conv2d(source, target, 3, stride, 1), nn.ReLU())

        self.fine = nn.Sequential(fused(3, 16, 2), fused(16, 24, 2), fused(24, 24))
        self.medium = nn.Sequential(fused(24, 32, 2), fused(32, 32))
        self.coarse = nn.Sequential(fused(32, 48, 2), fused(48, 48), fused(48, 48))
        self.merge = nn.Sequential(fused(104, 40), fused(40, 32))
        self.heatmap = nn.Conv2d(32, len(ROLES), 1)
        self.boxes = nn.Conv2d(32, 4, 1)
        self.attributes = nn.Conv2d(32, len(ATTRIBUTES), 1)

    def forward(self, image):
        fine = self.fine(image)
        medium = self.medium(fine)
        coarse = self.coarse(medium)
        feature = self.merge(torch.cat((fine, nn.functional.interpolate(medium, scale_factor=2, mode="nearest"),
                                        nn.functional.interpolate(coarse, scale_factor=4, mode="nearest")), dim=1))
        return self.heatmap(feature), self.boxes(feature), self.attributes(feature)


def bootstrap(model, package, samples):
    import coremltools as ct
    from coremltools.libmilstoragepython import _BlobStorageReader

    source = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_ONLY)
    spec = source.get_spec()
    if json.loads(source.user_defined_metadata["turnover.visualControls.labels"]) != list(ROLES):
        raise ValueError("the packaged roles do not match the trainable detector")
    program = spec.mlProgram.functions["main"].block_specializations
    block, = program.values()
    constants = {op.outputs[0].name: op.attributes["val"] for op in block.operations if op.type == "const"}
    operations = [op for op in block.operations if op.type == "conv"]
    layers = [layer for layer in model.modules() if isinstance(layer, nn.Conv2d) and layer is not model.attributes]
    reader = _BlobStorageReader(str(package / "Data/com.apple.CoreML/weights/weight.bin"))
    if len(operations) != len(layers):
        raise ValueError("expected the shipped detector's fused convolution graph")
    with torch.inference_mode():
        for operation, layer in zip(operations, layers):
            for name in ("weight", "bias"):
                parameter = getattr(layer, name)
                value = constants[operation.inputs[name].arguments[0].name]
                dimensions = tuple(dimension.constant.size for dimension in value.type.tensorType.dimensions)
                if dimensions != tuple(parameter.shape):
                    raise ValueError("a stored convolution has an unexpected shape")
                if value.HasField("blobFileValue"):
                    if value.blobFileValue.fileName != "@model_path/weights/weight.bin":
                        raise ValueError("unexpected bundled weight storage")
                    raw = np.array(reader.read_fp16_data(value.blobFileValue.offset))
                else:
                    raw = np.frombuffer(value.immediateValue.tensor.bytes.values, dtype=np.uint16)
                parameter.copy_(torch.from_numpy(raw.view(np.float16).astype(np.float32).reshape(dimensions)))
        checked = Inference(model.eval())
        differences = []
        for index in (0, len(samples) // 2, len(samples) - 1):
            image = samples[index][0]
            expected = source.predict({"image": Image.fromarray(image.permute(1, 2, 0).numpy())})
            heat, boxes, _ = checked(image.unsqueeze(0).float() / 255)
            left = expected["heatmap"] >= 0.30
            right = heat.numpy() >= 0.30
            shared = np.count_nonzero(left & right)
            union = np.count_nonzero(left | right)
            overlap = shared / union if union else 1.
            delta = float(np.abs(boxes.numpy() - expected["boxes"]).mean())
            differences.append((round(overlap, 4), round(delta, 4)))
            if overlap < 0.90 or delta > 0.15:
                raise ValueError("reconstructed detector did not reproduce the frozen model on training images")
    print(f"bootstrap strong-peak overlap and mean box delta: {differences}", flush=True)
    return differences


class Inference(nn.Module):
    def __init__(self, model):
        super().__init__()
        self.model = model

    def forward(self, image):
        heat, boxes, attributes = self.model(image)
        score = heat.sigmoid()
        peaks = score == nn.functional.max_pool2d(score, 3, stride=1, padding=1)
        return score * peaks, torch.cat((boxes[:, :2].sigmoid(), boxes[:, 2:].clamp(-2, math.log(GRID)).exp()), dim=1), attributes.sigmoid()


class ProposalsOnly(nn.Module):
    def __init__(self, model):
        super().__init__()
        self.inference = Inference(model)

    def forward(self, image):
        heatmap, boxes, _ = self.inference(image)
        return heatmap, boxes


def mark_overlap(boxes, expected):
    center = boxes[:, :2].sigmoid()
    truth = expected[:, :2]
    dims = boxes[:, 2:].clamp(-2, math.log(GRID)).exp()
    expected_dims = expected[:, 2:].exp()
    low = torch.maximum(center - dims / 2, truth - expected_dims / 2)
    high = torch.minimum(center + dims / 2, truth + expected_dims / 2)
    shared = (high - low).clamp_min(0).prod(dim=1, keepdim=True)
    union = dims.prod(dim=1, keepdim=True) + expected_dims.prod(dim=1, keepdim=True) - shared
    return shared / union.clamp_min(1e-5)


def objective(outputs, labels, balanced=False):
    heat, box, attributes = outputs
    target, expected, evidence, known, hit = labels
    score = heat.sigmoid()
    positive = target.eq(1)
    total = positive.sum().clamp_min(1)
    positives = nn.functional.softplus(-heat) * (1 - score).square() * positive
    negatives = nn.functional.softplus(heat) * score.square() * (1 - target).pow(4) * (~positive * known)
    role_loss = (positives + negatives).sum() / total
    position_loss = ((box[:, :2].sigmoid() - expected[:, :2]).abs() * hit).sum() / total
    size_loss = ((box[:, 2:] - expected[:, 2:]).abs() * hit).sum() / total
    verified = evidence >= 0
    attribute_values = nn.functional.binary_cross_entropy_with_logits(attributes, evidence.clamp_min(0), reduction="none")
    attribute_loss = (attribute_values * verified).sum() / verified.sum().clamp_min(1)
    if balanced:
        frequencies = positive.sum(dim=(0, 2, 3), keepdim=True, dtype=torch.float32)
        role_weights = (frequencies.mean() / frequencies.clamp_min(1)).pow(0.35).clamp(0.7, 2.5)
        role_loss = (positives * role_weights + negatives).sum() / (positive * role_weights).sum().clamp_min(1)
        absent = evidence.eq(0)
        present = evidence.eq(1)
        absent_loss = (attribute_values * absent).sum(dim=(0, 2, 3)) / absent.sum(dim=(0, 2, 3)).clamp_min(1)
        present_loss = (attribute_values * present).sum(dim=(0, 2, 3)) / present.sum(dim=(0, 2, 3)).clamp_min(1)
        attribute_loss = (absent_loss + present_loss).mean() / 2
        size_loss += 0.7 * ((1 - mark_overlap(box, expected)) * hit).sum() / total
    return role_loss + position_loss + size_loss + 0.4 * attribute_loss


def retain_teacher(outputs, frozen, labels):
    heat, boxes, _ = outputs
    teacher_heat, teacher_boxes, _ = frozen
    target, _, _, known, _ = labels
    teacher_confidence = teacher_heat.sigmoid()
    # Unknown regions have no new human annotation. Retain the shipped detector's behaviour there, while
    # reviewed negatives can directly correct any old false positives. The attribute head has no teacher.
    margin = (known == 0) & (teacher_confidence >= 0.40) & (target < 0.5)
    denominator = margin.sum().clamp_min(1)
    role_change = ((heat - teacher_heat).square() * margin).sum() / denominator
    box_change = ((boxes - teacher_boxes).abs() * margin.any(dim=1, keepdim=True)).sum() / denominator
    return 0.04 * role_change + 0.12 * box_change


def validate(model, batches, device, balanced):
    model.eval()
    losses = []
    totals = torch.zeros(len(ATTRIBUTES), device=device)
    correct = torch.zeros_like(totals)
    with torch.inference_mode():
        for batch in batches:
            image, *labels = (item.to(device, dtype=torch.float32) for item in batch)
            outputs = model(image / 255)
            losses.append(objective(outputs, labels, balanced))
            attributes = labels[2]
            mask = attributes >= 0
            correct += (outputs[2].ge(0).eq(attributes.eq(1)) & mask).sum(dim=(0, 2, 3))
            totals += mask.sum(dim=(0, 2, 3))
    return torch.stack(losses).mean().item(), list(zip(correct.cpu().int().tolist(), totals.cpu().int().tolist()))


def export(model, destination, *, proposals_only=False):
    import coremltools as ct

    example = torch.rand(1, 3, SIDE, SIDE)
    graph = ProposalsOnly(model.cpu().eval()) if proposals_only else Inference(model.cpu().eval())
    traced = torch.jit.trace(graph.eval(), example)
    outputs = [ct.TensorType(name="heatmap", dtype=np.float32), ct.TensorType(name="boxes", dtype=np.float32)]
    if not proposals_only:
        outputs.append(ct.TensorType(name="attributes", dtype=np.float32))
    compiled = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
        inputs=[ct.ImageType(name="image", shape=example.shape, scale=1 / 255, color_layout=ct.colorlayout.RGB)],
        outputs=outputs, skip_model_load=True,
    )
    compiled.author = "TurnOver contributors"
    compiled.license = "GPL-3.0-or-later"
    compiled.short_description = "Desktop control proposals" if proposals_only else "Desktop control proposals and visual attribute predictions"
    compiled.version = "2.0" if proposals_only else "2.0-experiment"
    compiled.user_defined_metadata["turnover.visualControls.labels"] = json.dumps(ROLES)
    if not proposals_only:
        compiled.user_defined_metadata["turnover.visualControls.attributes"] = json.dumps(ATTRIBUTES)
    compiled.save(str(destination))


def collect(args, catalog):
    heldout_families = set()
    for manifest in args.holdout:
        for capture in rows(manifest)["captures"]:
            if capture["split"] == "held-out":
                catalog.claim(args.lab / capture["source"], "holdout")
                heldout_families.add(capture["family"].casefold())
    train = [screen for directory, family, limit in DENSE_TRAINING
             for screen in annotations(args.lab, directory, family, limit=limit, dense=True)]
    train += [screen for directory, family, allowed in DESKTOP_TRAINING
              for screen in annotations(args.lab, directory, family, allowed=allowed, dense=False)]
    train += list(transitions(args.qt, "train"))
    if args.icon_training:
        train += list(capture_training(args.icon_training, heldout_families))
    if args.desktop_supplement:
        train += list(capture_training(args.desktop_supplement, heldout_families, native_tiles=True))
    validation = [screen for directory, family, limit in DENSE_SELECTION
                  for screen in annotations(args.lab, directory, family, limit=limit, dense=True)]
    validation += list(transitions(args.ttk, "validation"))
    if args.desktop_selection:
        validation += list(capture_training(args.desktop_selection, heldout_families, native_tiles=True))
    if {screen.family for screen in train} & {screen.family for screen in validation}:
        raise ValueError("training and checkpoint selection must use different toolkit families")
    return train, validation


def main():
    global GRID
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lab", type=Path)
    parser.add_argument("qt", type=Path)
    parser.add_argument("ttk", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--holdout", type=Path, action="append", required=True)
    parser.add_argument("--epochs", type=int, default=18)
    parser.add_argument("--batch", type=int, default=12)
    parser.add_argument("--quick", action="store_true")
    parser.add_argument("--resume", type=Path)
    parser.add_argument("--icon-training", type=Path)
    parser.add_argument("--desktop-supplement", type=Path, help="manifest of annotated native-resolution desktop tiles")
    parser.add_argument("--desktop-selection", type=Path, help="manifest of app-disjoint selection tiles")
    parser.add_argument("--wide", action="store_true", help="use denser feature extraction and balanced desktop training")
    parser.add_argument("--bootstrap", type=Path, help="warm-start from the shipped .mlpackage with its exact proposal graph")
    args = parser.parse_args()
    if args.bootstrap and (args.resume or args.wide):
        parser.error("bootstrap uses the shipped architecture and cannot be combined with --resume or --wide")
    if args.epochs < 1 or args.batch < 1:
        parser.error("epochs and batch size must be positive")
    if args.desktop_selection and not args.desktop_supplement:
        parser.error("provide the desktop training manifest with the desktop selection data")
    if args.bootstrap:
        GRID = 64
    args.output.mkdir(parents=True, exist_ok=False)
    torch.manual_seed(2831)
    torch.set_num_threads(3)
    catalog = DataCatalog()
    train_screens, validation_screens = collect(args, catalog)
    if args.quick:
        train_screens, validation_screens = train_screens[::4], validation_screens[::3]
    training, train_counts, train_composition = prepare(train_screens, "train", catalog, quick=args.quick)
    validation, validation_counts, _ = prepare(validation_screens, "selection", catalog, quick=args.quick)
    provenance = {"trainingTiles": dict(train_counts), "selectionTiles": dict(validation_counts), "images": [
        {"path": str(path), "split": catalog.source_splits[path], "rgbSha256": digest}
        for path, digest in sorted(catalog.pixel_digests.items())]}
    (args.output / "sources.json").write_text(json.dumps(provenance, indent=2) + "\n")
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    if args.wide or args.bootstrap:
        weights = {"Generated panels": 0.9, "AppKit fixture": 0.9, "Qt6": 0.70, "qt6": 0.65}
        weights.update({screen.family: 3.2 for screen in train_screens if screen.native_tile})
        sampler = WeightedRandomSampler([weights.get(family, 2.0) for family in train_composition], len(training))
        train_batches = DataLoader(training, batch_size=args.batch, sampler=sampler)
    else:
        train_batches = DataLoader(training, batch_size=args.batch, shuffle=True)
    validation_batches = DataLoader(validation, batch_size=args.batch)
    model = BundledControls() if args.bootstrap else RetinaControls(wide=args.wide)
    teacher = None
    if args.bootstrap:
        provenance["bootstrapParity"] = bootstrap(model, args.bootstrap, training)
        (args.output / "sources.json").write_text(json.dumps(provenance, indent=2) + "\n")
        teacher = copy.deepcopy(model).requires_grad_(False).eval().to(device)
    model = model.to(device)
    if args.resume:
        model.load_state_dict(torch.load(args.resume, map_location="cpu", weights_only=True))
    print(f"{sum(parameter.numel() for parameter in model.parameters())} parameters on {device}", flush=True)
    learning_rate = 0.00012 if args.bootstrap else 0.00065 if args.resume else 0.0016
    if args.bootstrap and args.desktop_supplement:
        learning_rate = 0.00009
    balanced = args.wide or args.desktop_supplement is not None
    optimizer = torch.optim.AdamW(model.parameters(), lr=learning_rate, weight_decay=0.001)
    scheduler = torch.optim.lr_scheduler.CosineAnnealingLR(optimizer, args.epochs, eta_min=learning_rate / 16)
    weights_path = args.output / "weights.pt"
    best = math.inf
    for epoch in range(args.epochs):
        started = time.monotonic()
        model.train()
        losses = []
        for batch in train_batches:
            image, *targets = (item.to(device, dtype=torch.float32) for item in batch)
            optimizer.zero_grad(set_to_none=True)
            normalised = image / 255
            outputs = model(normalised)
            result = objective(outputs, targets, balanced)
            if teacher is not None:
                with torch.no_grad():
                    reference = teacher(normalised)
                result += retain_teacher(outputs, reference, targets)
            result.backward()
            optimizer.step()
            losses.append(result.detach())
        valid, attributes = validate(model, validation_batches, device, balanced)
        scheduler.step()
        print(f"{epoch + 1}: {torch.stack(losses).mean().item():.4f} training, {valid:.4f} selection, "
              f"attributes {attributes}, {time.monotonic() - started:.1f}s", flush=True)
        if valid < best:
            best = valid
            torch.save(model.state_dict(), weights_path)
    model.load_state_dict(torch.load(weights_path, map_location="cpu", weights_only=True))
    export(model, args.output / "RetinaVisualControls.mlpackage")


if __name__ == "__main__":
    main()
