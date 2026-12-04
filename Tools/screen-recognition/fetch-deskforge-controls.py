#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Stage native-resolution samples from the MIT-licensed DeskForge desktop corpus."""

import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
import hashlib
from io import BytesIO
import json
from pathlib import Path
import random
from urllib.error import URLError
from urllib.request import Request, urlopen

from PIL import Image
import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.parquet as pq


REVISION = "7a3923760e65974825aba6f21073e4e146a361c5"
SOURCE = f"https://huggingface.co/datasets/docling-project/DeskForge-1M/resolve/{REVISION}"
ROLES = {"push button": "button", "check box": "checkBox", "radio button": "radioButton",
         "combo box": "popUpButton", "entry": "textField", "editbar": "textField", "text": "textField", "slider": "slider",
         "progress bar": "progressBar", "menu item": "menuItem", "tree item": "treeViewItem",
         "list item": "listItem", "page tab": "tab"}
STATIC = {"label", "static", "heading", "separator", "title bar", "status bar"}
EXCLUDED = {"mousepad", "gnome-calculator", "xarchiver", "chromium-browser", "vscode",
            "blender", "orca", "orcaslicer", "krita", "gimp", "winmerge"}
SELECTION = {"pluma", "gnome-system-monitor"}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def bounded_download(path, lower, upper):
    url = f"{SOURCE}/{path}?download=true&offset={lower}"
    request = Request(url, headers={"Range": f"bytes={lower}-{upper}", "User-Agent": "TurnOver training lab"})
    for attempt in range(3):
        try:
            with urlopen(request, timeout=25) as response:
                actual = response.headers.get("Content-Range", "")
                if response.status != 206 or not actual.startswith(f"bytes {lower}-{upper}/"):
                    raise ValueError(f"unexpected byte range for {path}: HTTP {response.status}, {actual!r}")
                received = response.read(upper - lower + 2)
            if len(received) != upper - lower + 1:
                raise ValueError(f"incomplete sample from {path}")
            return received
        except (OSError, URLError) as error:
            if attempt == 2:
                raise OSError(f"unable to fetch an indexed sample from {path}") from error
    raise AssertionError("unreachable after download attempts")


def sources(index, plan):
    keys = set(plan)
    key_column = pa.array(list(keys), type=pa.string())
    by_key = defaultdict(dict)
    for batch in pq.ParquetFile(index).iter_batches(batch_size=65_536):
        selected = batch.filter(pc.is_in(batch["observation_key"], value_set=key_column))
        for row in selected.to_pylist():
            if row["kind"] in ("image", "leaf"):
                by_key[row["observation_key"]][row["kind"]] = row
    if by_key.keys() != keys or any(items.keys() != {"image", "leaf"} for items in by_key.values()):
        raise ValueError("at least one selected observation is missing a raster or role metadata")
    return by_key


def box(value):
    return tuple(value[key] for key in ("x", "y", "w", "h"))


def area(r):
    return max(0, r[2]) * max(0, r[3])


def intersect(a, b):
    left, top = max(a[0], b[0]), max(a[1], b[1])
    right, bottom = min(a[0] + a[2], b[0] + b[2]), min(a[1] + a[3], b[1] + b[3])
    return left, top, max(0, right - left), max(0, bottom - top)


def annotation(element, bounds):
    role = ROLES.get(element["role"])
    metadata = element.get("interaction") or {}
    flags = element.get("attrs", {}).get("states", {})
    if role == "textField" and not metadata.get("editable"):
        return None
    if not role:
        return None
    result = {"role": role, "bounds": bounds, "uid": element.get("uid")}
    if role in ("checkBox", "radioButton"):
        # AT-SPI reports positive state flags. For these two roles a missing checked flag denotes the empty state.
        result["checked"] = bool(flags.get("checked", metadata.get("checked", False)))
    if metadata.get("enabled") is False:
        result["disabled"] = True
    return result


def inspect_elements(elements, raster):
    controls = []
    negatives = []
    extent = (0, 0, *raster)
    for element in elements:
        if element.get("source") != "app" or element.get("app_name") in EXCLUDED or not element.get("rect"):
            continue
        bounds = box(element["rect"])
        if min(bounds[2:]) < 6 or area(intersect(bounds, extent)) != area(bounds):
            continue
        fragments = [box(fragment) for fragment in element.get("visible_fragments", [])]
        if sum(area(intersect(bounds, fragment)) for fragment in fragments) < area(bounds) * 0.90:
            continue
        mark = annotation(element, bounds)
        if mark:
            controls.append({**mark, "app": element["app_name"]})
        elif element["role"] in STATIC and element.get("visible_text_status") == "full_visible" and max(bounds[2:]) <= 300:
            negatives.append(bounds)
    return controls, negatives


def tile_bounds(anchor, width, height, size):
    x, y, w, h = anchor
    tw, th = min(width, max(size, w + 12)), min(height, max(size, h + 12))
    return min(max(0, (2 * x + w - tw) // 2), width - tw), min(max(0, (2 * y + h - th) // 2), height - th), tw, th


def viewport(item, key, requested, controls):
    seed = random.Random(key)
    if requested is not None:
        bounds = requested["bounds"]
        return tile_bounds(bounds, item["width"], item["height"], seed.choice((256, 352, 480)))
    candidates = [m for m in controls if m["app"] in SELECTION and m["role"] in ROLES.values()]
    if not candidates:
        return None
    candidates.sort(key=lambda m: (m["role"] == "button", max(m["bounds"][2:]), m["bounds"][1], m["bounds"][0]))
    anchor = seed.choice(candidates[:min(8, len(candidates))])["bounds"]
    # Retain neighbouring controls so selection sees context and realistic distractors.
    return tile_bounds(anchor, item["width"], item["height"], 512)


def fetch_tile(key, item, requested, offsets, output):
    image, leaf = offsets["image"], offsets["leaf"]
    if image["tar_path"] != leaf["tar_path"]:
        raise ValueError(f"the indexed observation spans two tar files: {key}")
    start = min(image["byte_offset"], leaf["byte_offset"])
    end = max(member["byte_offset"] + member["byte_size"] for member in (image, leaf))
    if end - start > 16_000_000:
        raise ValueError(f"oversized indexed sample: {key}")
    raw = bounded_download(image["tar_path"], start, end - 1)
    image_data, leaf_data = (raw[member["byte_offset"] - start:member["byte_offset"] - start + member["byte_size"]]
                             for member in (image, leaf))
    if (digest(image_data), digest(leaf_data)) != (image["sha256"], leaf["sha256"]):
        raise ValueError(f"source data differs from the pinned manifest: {key}")
    dimensions = item["width"], item["height"]
    controls, negatives = inspect_elements(json.loads(leaf_data), dimensions)
    rectangle = viewport(item, key, requested, controls)
    if rectangle is None:
        return None
    x, y, w, h = rectangle
    family = requested["app"] if requested else next(app for app in item["apps"] if app in SELECTION)
    included, blockers, removed = [], [], []
    for control in controls:
        b = control["bounds"]
        if area(intersect(b, rectangle)) != area(b):
            continue
        if control["app"] != family:
            blockers.append(b)
            continue
        mark = {field: value for field, value in control.items() if field not in ("app", "uid")}
        mark["bounds"] = b[0] - x, b[1] - y, *b[2:]
        included.append(mark)
    # A partially annotated rectangle only teaches background at visible, disjoint static captions.
    for negative in negatives:
        if area(intersect(negative, rectangle)) == area(negative) and not any(
            area(intersect(negative, control["bounds"])) for control in controls
        ):
            removed.append((negative[0] - x, negative[1] - y, *negative[2:]))
    if not included or (requested and not any(control.get("uid") == requested["uid"] for control in controls)):
        return None
    if not requested and blockers:
        return None  # An independent selection tile must contain controls from only the reserved application.
    with Image.open(BytesIO(image_data)) as raster:
        if raster.size != dimensions:
            raise ValueError(f"observation dimensions changed: {key}")
        target = output / f"{key}.png"
        raster.convert("RGB").crop((x, y, x + w, y + h)).save(target)
    return {"image": target.name, "family": family, "size": [w, h], "source": item["image_member"],
            "observation": key, "episode": item["episode_id"], "theme": item["theme"], "crop": rectangle,
            "sourceSha256": image["sha256"], "sha256": digest(target.read_bytes()),
            "targets": included, "exclusions": removed}


def training_plan(index, observations, multiplier):
    columns = ["before_key", "episode_id", "action_target_role", "action_target_app", "action_target_uid",
               "action_target_bbox_px", "transition_train_eligible"]
    choices = defaultdict(list)
    role_limit = {"push button": 48, "check box": 32, "radio button": 24, "combo box": 32, "slider": 25,
                  "entry": 17, "list item": 14, "menu item": 12, "page tab": 8}
    for batch in pq.ParquetFile(index).iter_batches(columns=columns, batch_size=32_768):
        for row in batch.to_pylist():
            app, role = row["action_target_app"], row["action_target_role"]
            if app in EXCLUDED or app in SELECTION or role not in role_limit or not row["transition_train_eligible"]:
                continue
            x, y, right, bottom = row["action_target_bbox_px"] or (0, 0, 0, 0)
            if min(right - x, bottom - y) < 8 or (role == "push button" and max(right - x, bottom - y) > 58):
                continue
            choices[role].append((row["before_key"], {"app": app, "role": role, "bounds": (x, y, right - x, bottom - y),
                                                     "uid": row["action_target_uid"]}))
    plan = {}
    seen_episodes = set()
    random_source = random.Random(2823)
    for role, limit in sorted(role_limit.items(), key=lambda item: item[1]):
        app_counts = Counter()
        theme_counts = Counter()
        for key, item in random_source.sample(choices[role], len(choices[role])):
            observation = observations.get(key)
            if not observation or item["app"] not in observation["apps"]:
                continue
            if observation["episode_id"] in seen_episodes or app_counts[item["app"]] >= max(3, limit // 4) * multiplier:
                continue
            if theme_counts[observation["theme"]] >= max(5, limit // 3) * multiplier:
                continue
            plan[key] = item
            seen_episodes.add(observation["episode_id"])
            app_counts[item["app"]] += 1
            theme_counts[observation["theme"]] += 1
            if app_counts.total() >= limit * multiplier:
                break
    return plan


def observations(path):
    columns = ["observation_key", "episode_id", "width", "height", "apps", "theme", "n_elements",
               "state_train_eligible", "image_member"]
    for batch in pq.ParquetFile(path).iter_batches(columns=columns, batch_size=32_768):
        yield from (item for item in batch.to_pylist() if item["state_train_eligible"] and item["n_elements"] > 0)


def select_reserved(rows, limit):
    seen = set()
    counts = Counter()
    chosen = {}
    random_source = random.Random(9128)
    for item in random_source.sample(rows, len(rows)):
        families = SELECTION.intersection(item["apps"])
        if len(families) != 1 or item["episode_id"] in seen:
            continue
        family = next(iter(families))
        if counts[family] >= limit:
            continue
        seen.add(item["episode_id"])
        chosen[item["observation_key"]] = item
        counts[family] += 1
        if counts.total() >= len(SELECTION) * limit:
            break
    return chosen


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index_directory", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--multiplier", type=int, choices=(1, 2, 3), default=1)
    parser.add_argument("--selection-per-app", type=int, default=32)
    parser.add_argument("--workers", type=int, default=10)
    args = parser.parse_args()
    if not 1 <= args.workers <= 16 or not 1 <= args.selection_per_app <= 150:
        parser.error("choose 1–16 download workers and 1–150 selection frames per app")
    args.output.mkdir(parents=True, exist_ok=False)
    available = {item["observation_key"]: item for item in observations(args.index_directory / "train.parquet")}
    requested = training_plan(args.index_directory / "train-transitions.parquet", available, args.multiplier)
    reserved = select_reserved(list(observations(args.index_directory / "test_app.parquet")), args.selection_per_app)
    by_key = {**{key: available[key] for key in requested}, **reserved}
    del available
    print(f"Selected {len(requested)} training and {len(reserved)} independent selection observations", flush=True)
    index = sources(args.index_directory / "shard_members.parquet", by_key)
    def stage(key):
        return fetch_tile(key, by_key[key], requested.get(key), index[key], args.output)
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        items = dict(zip(by_key, pool.map(stage, by_key)))
    for split, keys in (("training", requested), ("selection", reserved)):
        captures = [items[key] for key in keys if items[key]]
        path = args.output / f"{split}.json"
        path.write_text(json.dumps({"revision": REVISION, "license": "MIT", "captures": captures}, indent=2) + "\n")
        print(split, len(captures), dict(Counter(c["family"] for c in captures)),
              dict(Counter(t["role"] for c in captures for t in c["targets"])), flush=True)


if __name__ == "__main__":
    main()
