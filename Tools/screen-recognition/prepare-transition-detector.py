#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Assemble a grouped Create ML detector corpus from recorded native sequences."""

import argparse
from collections import defaultdict
from hashlib import sha256
import json
from pathlib import Path

from PIL import Image


PHASES = ("before", "focus", "hover", "after")
EXCLUDED_TRAINING = ("win98-", "vlc-", "tk-", "debian-", "gtk4-", "sumatra-", "winmerge-", "blender-", "orca-", "dos")


def annotation(role, rect, offset=(0, 0)):
    x, y, width, height = rect
    return {"label": role, "coordinates": {"x": x - offset[0] + width / 2, "y": y - offset[1] + height / 2,
                                           "width": width, "height": height}}


def window_groups(manifest, expected_split):
    rows = json.loads(manifest.read_text())["sequences"]
    panels = defaultdict(list)
    for row in rows:
        if row["split"] != expected_split:
            raise ValueError(f"{manifest}: expected split {expected_split}")
        panel = row["panel"]
        panels[(row["family"], row["session"], panel)].append(row)
    return panels


def assemble(output, reference, train_manifest, validate_manifest):
    training = output / "train"
    validation = output / "validation"
    training.mkdir(parents=True, exist_ok=False)
    validation.mkdir(exist_ok=False)
    split_hashes = {}

    def keep(picture, split):
        with Image.open(picture) as source:
            image = source.convert("RGB")
            digest = sha256(image.tobytes()).digest()
        claimed = split_hashes.setdefault(digest, split)
        if claimed != split:
            raise ValueError(f"{picture}: identical raster in both {claimed} and {split}")
        return image

    baseline = []
    for row in json.loads((reference / "annotations.json").read_text()):
        filename = row["imagefilename"]
        if any(token in filename.lower() for token in EXCLUDED_TRAINING):
            continue
        path = reference / filename
        keep(path, "train")
        name = f"base-{filename}"
        (training / name).symlink_to(path.resolve(strict=True))
        baseline.append({"imagefilename": name, "annotation": row["annotation"]})

    def augment(manifest, split, destination):
        panels = window_groups(manifest, split)
        families = {key[0] for key in panels}
        sessions = {key[1] for key in panels}
        samples = []
        for (family, _, panel), controls in sorted(panels.items()):
            # Keep geometries of disabled widgets and leave the copied decorative glyph
            # unannotated. All four appearances of a control stay in the same split.
            for phase in PHASES:
                labelled = [(row["role"], row["frames"][phase]["rect"])
                            for row in controls if row["role"] != "background"]
                first = controls[0]["frames"][phase]
                index = PHASES.index(phase)
                path = manifest.parent / first["image"]
                image = keep(path, split)
                name = f"{family}-{panel}-{phase}-full.png"
                image.save(destination / name)
                samples.append({"imagefilename": name,
                                "annotation": [annotation(role, rect) for role, rect in labelled]})
                for row in controls:
                    if split == "train" and row["role"] == "button" and row["kind"] == "enabled":
                        continue
                    frame = row["frames"][phase]
                    # The primary snapshot records the same layout, but use the target's
                    # own frame to preserve its measured hover, focus or value state.
                    source = keep(manifest.parent / frame["image"], split)
                    x, y, width, height = frame["rect"]
                    side = max(96, min(384, round(max(width, height) * 1.4)))
                    if max(width, height) > side * 0.9:
                        continue
                    left = min(max(0, round(x + width / 2 - side / 2)), max(0, source.width - side))
                    top = min(max(0, round(y + height / 2 - side / 2)), max(0, source.height - side))
                    right, bottom = min(left + side, source.width), min(top + side, source.height)
                    region = []
                    crosses_control = False
                    for role, rect in labelled:
                        ox, oy, ow, oh = rect
                        shared_width = min(right, ox + ow) - max(left, ox)
                        shared_height = min(bottom, oy + oh) - max(top, oy)
                        if shared_width <= 0 or shared_height <= 0:
                            continue
                        if shared_width < ow or shared_height < oh:
                            if shared_width * shared_height > ow * oh * 0.2:
                                crosses_control = True
                            continue
                        region.append(annotation(role, rect, (left, top)))
                    if crosses_control or (row["role"] != "background" and not region):
                        continue
                    name = f"{row['id']}-{index}.png"
                    source.crop((left, top, right, bottom)).save(destination / name)
                    samples.append({"imagefilename": name, "annotation": region})
        return samples, families, sessions

    train, train_families, train_sessions = augment(train_manifest, "train", training)
    validate, validate_families, validate_sessions = augment(validate_manifest, "validation", validation)
    if train_families & validate_families or train_sessions & validate_sessions:
        raise ValueError("Toolkit and capture session must remain in separate splits")
    for destination, samples in ((training, baseline + train), (validation, validate)):
        (destination / "annotations.json").write_text(json.dumps(samples) + "\n")
    provenance = {"referenceTraining": len(baseline), "nativeTransitionTraining": len(train),
                  "nativeTransitionValidation": len(validate), "referenceTrainingExcludedFilenameTokens": EXCLUDED_TRAINING,
                  "nativeTrainingFamilies": sorted(train_families), "nativeValidationFamilies": sorted(validate_families)}
    (output / "provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")
    print(json.dumps(provenance), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("reference_training", type=Path)
    parser.add_argument("native_training", type=Path)
    parser.add_argument("native_validation", type=Path)
    args = parser.parse_args()
    assemble(args.output, args.reference_training, args.native_training, args.native_validation)


if __name__ == "__main__":
    main()
