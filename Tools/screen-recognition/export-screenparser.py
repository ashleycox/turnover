#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Export the pinned ScreenParser reference checkpoint for offline profiling."""

import argparse
import hashlib
import importlib
import json
from pathlib import Path

import coremltools as ct
import torch

CHECKPOINT_SHA256 = "dbcb4f583ccfdb8100a68e606525c247890a2de4c1a54b14741e0ee29ce0ab88"
# Permit only the standard model layers and loss metadata stored in this pinned checkpoint.
CHECKPOINT_TYPES = {
    "torch.nn.modules.activation": "SiLU",
    "torch.nn.modules.batchnorm": "BatchNorm2d",
    "torch.nn.modules.container": "ModuleList Sequential",
    "torch.nn.modules.conv": "Conv2d",
    "torch.nn.modules.linear": "Identity",
    "torch.nn.modules.loss": "BCEWithLogitsLoss",
    "torch.nn.modules.pooling": "MaxPool2d",
    "torch.nn.modules.upsampling": "Upsample",
    "ultralytics.nn.modules.block": "Attention Bottleneck C2PSA C3k C3k2 DFL PSABlock SPPF",
    "ultralytics.nn.modules.conv": "Concat Conv DWConv",
    "ultralytics.nn.modules.head": "Detect",
    "ultralytics.nn.tasks": "DetectionModel",
    "ultralytics.utils": "IterableSimpleNamespace",
    "ultralytics.utils.loss": "BboxLoss DFLoss v8DetectionLoss",
    "ultralytics.utils.tal": "TaskAlignedAssigner",
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--size", type=int, default=640)
    args = parser.parse_args()
    if args.size < 320 or args.size % 32 != 0 or args.size > 1280:
        parser.error("--size must be a multiple of 32 between 320 and 1280")
    with args.checkpoint.open("rb") as file:
        if hashlib.file_digest(file, "sha256").hexdigest() != CHECKPOINT_SHA256:
            parser.error("checkpoint does not match the pinned ScreenParser revision")

    allowed = []
    for module, names in CHECKPOINT_TYPES.items():
        allowed.extend(getattr(importlib.import_module(module), name) for name in names.split())
    with torch.serialization.safe_globals(allowed):
        checkpoint = torch.load(args.checkpoint, map_location="cpu", weights_only=True)
    torch.set_num_threads(4)
    model = (checkpoint.get("ema") or checkpoint["model"]).float().eval().fuse()
    head = model.model[-1]
    head.export = True
    head.format = "coreml"
    head.dynamic = False
    example = torch.zeros(1, 3, args.size, args.size)
    with torch.inference_mode():
        model(example)
        traced = torch.jit.trace(model, example)
    converted = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=tuple(example.shape), scale=1 / 255)],
        outputs=[ct.TensorType(name="detections")],
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
        skip_model_load=True,
    )
    converted.user_defined_metadata["turnover.screenparser.labels"] = json.dumps(
        [model.names[index] for index in range(len(model.names))]
    )
    converted.user_defined_metadata["turnover.screenparser.checkpoint.sha256"] = CHECKPOINT_SHA256
    converted.save(str(args.output))


if __name__ == "__main__":
    main()
