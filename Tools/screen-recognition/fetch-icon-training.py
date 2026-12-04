#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fetch an app-disjoint subset of UI-Vision's real desktop icon targets for training."""

import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
import hashlib
from io import BytesIO
import json
from pathlib import Path
from urllib.request import urlopen

from PIL import Image


REVISION = "766c66aeffef16608d4916525902d9fb2598d7ce"
URL = f"https://huggingface.co/datasets/ServiceNow/ui-vision/resolve/{REVISION}"
FAMILIES = ("Gnumeric", "draw.io", "Scribus", "Natron", "QGIS", "GrassGIS", "OpenToonz", "OpenBoard",
            "Eclipse", "Code::Blocks", "Calibre", "Shotcut", "Inkscape")


def fetch(path):
    with urlopen(f"{URL}/{path}", timeout=35) as response:
        return response.read()


def prepare(item, folder, cache):
    source, annotations = item
    name = Path(source).name
    cached = cache / name if cache else None
    data = cached.read_bytes() if cached and cached.is_file() else fetch(f"images/{source}")
    with Image.open(BytesIO(data)) as image:
        width, height = image.size
    targets = []
    for annotation in annotations:
        if annotation["image_size"] != [width, height]:
            raise ValueError(f"{source}: annotation does not fit the published raster")
        left, top, right, bottom = annotation["bbox"]
        if 0 <= left < right <= width and 0 <= top < bottom <= height:
            targets.append({"role": "button", "bounds": [left, top, right - left, bottom - top],
                            "datasetLabel": annotation["prompt_to_evaluate"]})
    if not targets:
        raise ValueError(f"{source}: no contained targets")
    (folder / name).write_bytes(data)
    return {"source": source, "image": name, "size": [width, height], "family": annotations[0]["platform"],
            "sha256": hashlib.sha256(data).hexdigest(), "targets": targets}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--screens-per-app", type=int, default=7)
    parser.add_argument("--cache", type=Path, help="reuse image files from an earlier run of this pinned revision")
    args = parser.parse_args()
    if not 1 <= args.screens_per_app <= 20:
        parser.error("screens per application must be between 1 and 20")
    args.output.mkdir(parents=True, exist_ok=False)
    source = json.loads(fetch("annotations/element_grounding/element_grounding_basic.json"))
    families = defaultdict(lambda: defaultdict(list))
    for row in source:
        if row["platform"] in FAMILIES and row["category"] == "Button" and row["element_type"] == "icon":
            width, height = row["image_size"]
            left, top, right, bottom = row["bbox"]
            if 0 <= left < right <= width and 0 <= top < bottom <= height:
                families[row["platform"]][row["image_path"]].append(row)
    selected = []
    for family in FAMILIES:
        captures = families[family]
        # Prefer screens with several reviewed icons. Digest order makes ties independent of dataset row ordering.
        ordered = sorted(captures, key=lambda path: (-len(captures[path]), hashlib.sha256(path.encode()).hexdigest()))
        selected.extend((path, captures[path]) for path in ordered[:args.screens_per_app])
    if len({path for path, _ in selected}) != len(selected):
        raise ValueError("image appeared in two application families")
    with ThreadPoolExecutor(max_workers=8) as pool:
        captures = list(pool.map(lambda item: prepare(item, args.output, args.cache), selected))
    output = {"revision": REVISION, "license": "MIT", "captures": captures}
    (args.output / "training.json").write_text(json.dumps(output, indent=2) + "\n")
    print(f"{len(captures)} windows, {sum(len(item['targets']) for item in captures)} reviewed icons", flush=True)


if __name__ == "__main__":
    main()
