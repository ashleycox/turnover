#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Combine annotated data and prepare native-scale crops for the control detector."""

import argparse
import json
import random
import shutil
from pathlib import Path

from PIL import Image, ImageEnhance


def annotations(directory):
    return json.loads((directory / "annotations.json").read_text())


def mixed_training(source_dirs, output, copies):
    rng = random.Random(2768)
    rows = []
    output.mkdir(parents=True, exist_ok=True)
    for index, directory in enumerate(source_dirs):
        for row in annotations(directory):
            image_path = directory / row["imagefilename"]
            image = Image.open(image_path).convert("RGB")
            name = f"{index}-{image_path.stem}"
            for copy in range(copies if index else 1):
                scale = 1 if copy == 0 else rng.uniform(0.82, 1.22)
                size = (max(1, round(image.width * scale)), max(1, round(image.height * scale)))
                samples = image.resize(size, Image.Resampling.BILINEAR) if copy else image
                side = max(280, max(samples.size))
                pad_x = (side - samples.width) // 2 if not copy else rng.randrange(side - samples.width + 1)
                pad_y = (side - samples.height) // 2 if not copy else rng.randrange(side - samples.height + 1)
                padded = Image.new("RGB", (side, side), samples.getpixel((0, 0)))
                padded.paste(samples, (pad_x, pad_y))
                filename = f"{name}-{copy}.png"
                if copy:
                    padded = ImageEnhance.Contrast(padded).enhance(rng.uniform(0.84, 1.14))
                    padded = ImageEnhance.Brightness(padded).enhance(rng.uniform(0.92, 1.10))
                padded.save(output / filename)
                sx, sy = samples.width / image.width, samples.height / image.height
                labels = []
                for item in row["annotation"]:
                    box = item["coordinates"]
                    labels.append({"label": item["label"], "coordinates": {
                        "x": box["x"] * sx + pad_x, "y": box["y"] * sy + pad_y,
                        "width": box["width"] * sx, "height": box["height"] * sy,
                    }})
                rows.append({"imagefilename": filename, "annotation": labels})
    (output / "annotations.json").write_text(json.dumps(rows) + "\n")


def for_replay(source, output):
    output.mkdir(parents=True, exist_ok=True)
    fixtures = []
    for row in annotations(source):
        path = source / row["imagefilename"]
        with Image.open(path) as image:
            fixtures.append({"name": path.stem, "width": image.width, "height": image.height})
        if source.resolve() != output.resolve():
            shutil.copyfile(path, output / path.name)
    (output / "fixtures.json").write_text(json.dumps(fixtures) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="operation", required=True)
    mix = commands.add_parser("mix")
    mix.add_argument("output", type=Path)
    mix.add_argument("sources", type=Path, nargs="+")
    mix.add_argument("--copies", type=int, default=8)
    replay = commands.add_parser("replay")
    replay.add_argument("source", type=Path)
    replay.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.operation == "mix" and args.copies > 0:
        mixed_training(args.sources, args.output, args.copies)
    elif args.operation == "replay":
        for_replay(args.source, args.output)
    else:
        mix.error("--copies must be positive")


if __name__ == "__main__":
    main()
