#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Fetch a small fixed subset of UI-Vision's sparse button targets for comparison."""

import argparse
import json
from pathlib import Path
from urllib.request import urlopen

DATASET = "https://huggingface.co/datasets/ServiceNow/ui-vision/resolve/766c66aeffef16608d4916525902d9fb2598d7ce"
SAMPLES = {
    "darktable": "2d274f7f0bfda0eaa227a4d3c07ef642",
    "freecad": "783198177de74fba6d7ed487d3e4347f",
    "qt-creator": "3b9fcd8df661e4375a735dcfd17a9a03",
    "libreoffice": "af4d6ab50f04fa189d5ae0f7b0984fc5",
}


def fetch(path):
    with urlopen(f"{DATASET}/{path}", timeout=30) as response:
        return response.read()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    directory = parser.parse_args().directory
    directory.mkdir(parents=True, exist_ok=True)
    source = json.loads(fetch("annotations/element_grounding/element_grounding_basic.json"))
    fixtures = []
    for name, image in SAMPLES.items():
        path = f"element_grounding/{image}.png"
        rows = [row for row in source if row["image_path"] == path and row["category"] == "Button"]
        width, height = rows[0]["image_size"]
        controls = []
        for row in rows:
            x, y, right, bottom = row["bbox"]
            controls.append(dict(role="button", x=x, y=y, width=right - x, height=bottom - y))
        (directory / f"{name}.png").write_bytes(fetch(f"images/{path}"))
        fixtures.append(dict(name=name, width=width, height=height, controls=controls, sparse=True))
    (directory / "fixtures.json").write_text(json.dumps(fixtures, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
