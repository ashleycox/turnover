#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Package the reviewed public lab transitions without adding their pixels to training."""

import argparse
import json
from pathlib import Path


def load(path):
    return json.loads(path.read_text())


def pack(lab, output, doszip):
    output.mkdir(parents=True, exist_ok=False)
    sequences = []
    by_environment = {item["environment"]: item for item in load(lab / "observed-transitions.json")["sequences"]}

    def link(source, family):
        name = f"{family}-{source.name}"
        destination = output / name
        if not destination.exists():
            destination.symlink_to(source.resolve(strict=True))
        elif destination.resolve() != source.resolve(strict=True):
            raise ValueError(f"Different images share {destination.name}")
        return name

    def add(identity, family, role, box, before, after=None, values=(None, None), *,
            effect=None, kind="unknown", evidence=None):
        frames = {"before": {"image": link(before, family), "rect": box, "value": values[0]}}
        if after is not None:
            frames["after"] = {"image": link(after, family), "rect": box, "value": values[1]}
        row = {"id": identity, "family": family, "session": f"{family}-public-lab",
               "source": "reviewed-lab", "split": "holdout", "role": role, "kind": kind, "frames": frames}
        if effect is not None:
            row["observedEffect"] = effect
        if evidence is not None:
            row["evidence"] = evidence
        sequences.append(row)

    def observed(environment):
        item = by_environment[environment]
        return (lab / item["before"], lab / item["after"]), item

    win = "windows98-setup"
    (before, after), source = observed("Windows 98 SE Setup directory")
    add("directory-default", win, "radioButton", [309, 182, 13, 13], before, after,
        ("checked", "unchecked"), kind="enabled", evidence=source)
    add("directory-other", win, "radioButton", [309, 209, 13, 13], before, after,
        ("unchecked", "checked"), kind="enabled", evidence=source)
    add("directory-decoration", win, "background", [164, 125, 112, 200], before, after,
        effect="unchanged", kind="decoration", evidence="Wizard illustration remains untouched")
    add("directory-back", win, "button", [380, 397, 75, 23], before,
        kind="disabled", evidence="Back is painted with disabled lettering on this setup page")
    (before, after), source = observed("Windows 98 SE Setup components")
    add("desktop-themes", win, "checkBox", [162, 279, 14, 14], before, after,
        ("unchecked", "checked"), kind="enabled", evidence=source)
    add("internet-tools-stable", win, "checkBox", [162, 297, 14, 14], before, after,
        ("checked", "checked"), effect="unchanged", evidence=source)
    (before, after), source = observed("Windows 98 SE Setup user information")
    add("setup-name", win, "textField", [561, 440, 499, 46], before, after, ("", "TurnOver Lab"),
        kind="enabled", evidence=source)
    add("setup-company-stable", win, "textField", [561, 518, 499, 47], before, after, ("", ""),
        effect="unchanged", evidence=source)

    (before, after), source = observed("Debian 13.8 Xfce GTK sample")
    add("preview-space", "gtk3-guest", "checkBox", [430, 237, 16, 16], before, after,
        ("unchecked", "checked"), kind="enabled", evidence=source)
    add("studio-stable", "gtk3-guest", "radioButton", [430, 316, 16, 16], before, after,
        ("checked", "checked"), effect="unchanged", evidence=source)
    add("field-stable", "gtk3-guest", "radioButton", [509, 316, 16, 16], before, after,
        ("unchecked", "unchecked"), effect="unchanged", evidence=source)
    add("gtk-slider-stable", "gtk3-guest", "slider", [438, 367, 482, 23], before, after,
        (45, 45), effect="unchanged", evidence=source)

    (before, after), source = observed("VLC 3.0.24 Windows x64 under Wine 11.0")
    add("vlc-elapsed-seek", "wine-vlc", "slider", [107, 808, 993, 19], before, after,
        (0.42, 0.75), evidence=source)
    add("vlc-cone", "wine-vlc", "background", [420, 300, 345, 355], before, after,
        effect="unchanged", kind="decoration", evidence="The player artwork is read-only")

    before, checked, restored = [doszip / f"beep-{name}.png" for name in ("before", "checked", "restored")]
    for identity, first, last, values in [
        ("doszip-beep-on", before, checked, ("unchecked", "checked")),
        ("doszip-beep-off", checked, restored, ("checked", "unchecked")),
    ]:
        add(identity, "freedos-doszip", "checkBox", [253, 81, 23, 12], first, last, values,
            kind="enabled", evidence="Reversible PS/2 click in the exported disposable guest")
    for index, (y, value) in enumerate([(98, True), (114, True), (130, True), (146, False),
                                       (162, False), (178, False), (210, True), (242, True),
                                       (258, False), (290, False)]):
        state = "checked" if value else "unchecked"
        add(f"doszip-neighbour-{index:02d}", "freedos-doszip", "checkBox", [253, y, 23, 11],
            before, checked, (state, state), effect="unchanged",
            evidence="Manually reviewed neighbouring indicator stayed unchanged on the Beep click")

    gui = lab / "generic-interaction" / "held-out" / "source-gui"
    for row in load(gui / "annotations.json"):
        path = gui / row["imagefilename"]
        family = next((name for name in ("winmerge", "blender", "orca") if name in path.stem), None)
        if family is None:
            raise ValueError(f"Unassigned application family for {path.name}")
        for index, item in enumerate(row["annotation"]):
            rect = item["coordinates"]
            width, height = rect["width"], rect["height"]
            box = [rect["x"] - width / 2, rect["y"] - height / 2, width, height]
            add(f"{path.stem}-{index:02d}", family, item["label"], box, path,
                evidence="Existing reviewed held-out desktop geometry")
    (output / "sequences.json").write_text(json.dumps({"version": 1, "sequences": sequences}, indent=2) + "\n")

    ledgers = sorted((lab / "generic-interaction").rglob("ledger.json"))
    ledger_index = []
    for path in ledgers:
        ledger = load(path)
        ledger_index.append({"source": str(path.relative_to(lab)), "mode": ledger["mode"],
                             "events": len(ledger["events"]), "hasFramePairs": False})
    provenance = {"reviewedSequences": len(sequences), "eventOnlyLedgers": ledger_index}
    (output / "provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")
    print(f"{len(sequences)} sequences and {len(ledger_index)} event-only ledgers", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lab", type=Path)
    parser.add_argument("doszip", type=Path, help="directory with the captured before, checked, and restored PNGs")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    pack(args.lab, args.output, args.doszip)


if __name__ == "__main__":
    main()
