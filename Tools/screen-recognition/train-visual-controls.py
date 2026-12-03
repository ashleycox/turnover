#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Train a compact desktop control detector and export it to Core ML."""

import argparse
import json
import math
from pathlib import Path

import numpy as np
from PIL import Image
import torch
from torch import nn
from torch.utils.data import DataLoader, TensorDataset


SIDE = 256
STRIDE = 4
GRID = SIDE // STRIDE
ROLES = ("button", "checkBox", "radioButton", "popUpButton", "textField", "slider", "progressBar")


def convolution(source, target, stride=1):
    return nn.Sequential(nn.Conv2d(source, target, 3, stride, 1, bias=False), nn.BatchNorm2d(target), nn.ReLU())


class Detector(nn.Module):
    def __init__(self):
        super().__init__()
        self.fine = nn.Sequential(convolution(3, 16, 2), convolution(16, 24, 2), convolution(24, 24))
        self.medium = nn.Sequential(convolution(24, 32, 2), convolution(32, 32))
        self.coarse = nn.Sequential(convolution(32, 48, 2), convolution(48, 48), convolution(48, 48))
        self.merge = nn.Sequential(convolution(104, 40), convolution(40, 32))
        self.heatmap = nn.Conv2d(32, len(ROLES), 1)
        self.boxes = nn.Conv2d(32, 4, 1)
        nn.init.constant_(self.heatmap.bias, -2.2)

    def forward(self, image):
        fine = self.fine(image)
        medium = self.medium(fine)
        coarse = self.coarse(medium)
        medium = nn.functional.interpolate(medium, scale_factor=2, mode="nearest")
        coarse = nn.functional.interpolate(coarse, scale_factor=4, mode="nearest")
        features = self.merge(torch.cat((fine, medium, coarse), dim=1))
        return self.heatmap(features), self.boxes(features)


class Inference(nn.Module):
    def __init__(self, detector):
        super().__init__()
        self.detector = detector

    def forward(self, image):
        logits, raw_boxes = self.detector(image)
        probability = logits.sigmoid()
        peaks = probability == nn.functional.max_pool2d(probability, kernel_size=3, stride=1, padding=1)
        offset = raw_boxes[:, :2].sigmoid()
        dimensions = raw_boxes[:, 2:].clamp(-2, math.log(GRID)).exp()
        return probability * peaks, torch.cat((offset, dimensions), dim=1)


def encode(image_path, objects):
    with Image.open(image_path) as source:
        image = source.convert("RGB")
    side = max(280, image.width, image.height)
    left, top = (side - image.width) // 2, (side - image.height) // 2
    padded = Image.new("RGB", (side, side), image.getpixel((0, 0)))
    padded.paste(image, (left, top))
    target_image = np.asarray(padded.resize((SIDE, SIDE), Image.Resampling.BILINEAR)).transpose(2, 0, 1)
    heatmap = np.zeros((len(ROLES), GRID, GRID), dtype=np.float16)
    boxes = np.zeros((4, GRID, GRID), dtype=np.float16)
    mask = np.zeros((1, GRID, GRID), dtype=np.uint8)
    scale = GRID / side
    for obj in objects:
        role = ROLES.index(obj["label"])
        rect = obj["coordinates"]
        x, y = (rect["x"] + left) * scale, (rect["y"] + top) * scale
        width, height = rect["width"] * scale, rect["height"] * scale
        cx, cy = min(int(x), GRID - 1), min(int(y), GRID - 1)
        radius_x = max(1, min(7, int(width / 5)))
        radius_y = max(1, min(4, int(height / 5)))
        for row in range(max(0, cy - radius_y), min(GRID, cy + radius_y + 1)):
            for col in range(max(0, cx - radius_x), min(GRID, cx + radius_x + 1)):
                distance = ((col - cx) / radius_x) ** 2 + ((row - cy) / radius_y) ** 2
                heatmap[role, row, col] = max(heatmap[role, row, col], math.exp(-4.5 * distance))
        boxes[:, cy, cx] = (x - cx, y - cy, math.log(width), math.log(height))
        mask[:, cy, cx] = 1
    return target_image, heatmap, boxes, mask


def dataset(path):
    rows = json.loads((path / "annotations.json").read_text())
    samples = [encode(path / row["imagefilename"], row["annotation"]) for row in rows]
    return TensorDataset(*(torch.from_numpy(np.stack(column)) for column in zip(*samples)))


def loss(model, batch, device):
    image, target, expected, mask = (x.to(device, dtype=torch.float32) for x in batch)
    logits, boxes = model(image / 255)
    score = logits.sigmoid()
    positive = target.eq(1)
    negative = (1 - target).pow(4)
    objects = positive.sum().clamp_min(1)
    object_loss = (nn.functional.softplus(-logits) * (1 - score).pow(2) * positive
                   + nn.functional.softplus(logits) * score.pow(2) * negative * ~positive).sum() / objects
    offset_loss = ((boxes[:, :2].sigmoid() - expected[:, :2]).abs() * mask).sum() / objects
    size_loss = ((boxes[:, 2:] - expected[:, 2:]).abs() * mask).sum() / objects
    return object_loss + offset_loss + size_loss


def export(model, path):
    import coremltools as ct

    example = torch.rand(1, 3, SIDE, SIDE)
    traced = torch.jit.trace(Inference(model.cpu().eval()).eval(), example)
    model = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
        inputs=[ct.ImageType(name="image", shape=example.shape, scale=1 / 255, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="heatmap", dtype=np.float32), ct.TensorType(name="boxes", dtype=np.float32)],
    )
    model.author = "TurnOver contributors"
    model.license = "GPL-3.0-or-later"
    model.short_description = "Visual control proposals for desktop screen recognition"
    model.version = "1.0"
    model.user_defined_metadata["turnover.visualControls.labels"] = json.dumps(ROLES)
    model.save(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("training", type=Path)
    parser.add_argument("validation", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--epochs", type=int, default=24)
    parser.add_argument("--batch", type=int, default=16)
    args = parser.parse_args()
    torch.manual_seed(2705)
    torch.set_num_threads(4)
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    train = DataLoader(dataset(args.training), batch_size=args.batch, shuffle=True)
    validation = DataLoader(dataset(args.validation), batch_size=args.batch)
    model = Detector().to(device)
    optimizer = torch.optim.AdamW(model.parameters(), lr=0.002)
    scheduler = torch.optim.lr_scheduler.CosineAnnealingLR(optimizer, args.epochs, eta_min=0.00008)
    best = float("inf")
    print(f"{len(train.dataset)} training, {len(validation.dataset)} validation on {device}", flush=True)
    for epoch in range(args.epochs):
        model.train()
        train_loss = []
        for batch in train:
            optimizer.zero_grad(set_to_none=True)
            value = loss(model, batch, device)
            value.backward()
            optimizer.step()
            train_loss.append(value.detach())
        model.eval()
        with torch.inference_mode():
            validation_loss = torch.stack([loss(model, batch, device) for batch in validation]).mean().item()
        scheduler.step()
        print(f"{epoch + 1:2} training {torch.stack(train_loss).mean().item():.4f} validation {validation_loss:.4f}", flush=True)
        if validation_loss < best:
            best = validation_loss
            weights = {key: weight.detach().cpu().clone() for key, weight in model.state_dict().items()}
    model.load_state_dict(weights)
    export(model, args.output)


if __name__ == "__main__":
    main()
