#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Render labelled desktop controls and confusers for Create ML. Requires Pillow."""

import argparse
import json
import random
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont


@dataclass(frozen=True)
class Theme:
    background: str
    surface: str
    well: str
    border: str
    text: str
    accent: str
    form: str
    font: str


THEMES = (
    Theme("#d4d0c8", "#dfdcd3", "#ffffff", "#74716a", "#181512", "#000080", "bevel", "Geneva.ttf"),
    Theme("#efeef0", "#f7f7f8", "#ffffff", "#a1a1a7", "#29292f", "#146eea", "round", "Helvetica.ttc"),
    Theme("#26272a", "#36383b", "#202124", "#65686e", "#eeeeee", "#4f8bd8", "round", "HelveticaNeue.ttc"),
    Theme("#353535", "#4c4c4c", "#252525", "#646464", "#eeeeee", "#d57838", "flat", "Avenir.ttc"),
    Theme("#d8e3ed", "#e8f0f7", "#ffffff", "#67788e", "#1f303f", "#326da3", "bevel", "LucidaGrande.ttc"),
    Theme("#15202a", "#243444", "#131e29", "#52738e", "#e6f1f9", "#67adba", "flat", "Monaco.ttf"),
    Theme("#edede8", "#ffffff", "#f6f6f1", "#7f8178", "#272721", "#20764e", "round", "Avenir Next.ttc"),
    Theme("#e5d8ec", "#f4e9f7", "#fff9ff", "#82678c", "#381f42", "#954596", "flat", "Helvetica.ttc"),
    Theme("#141414", "#252525", "#080808", "#9c9c9c", "#f9f9f9", "#8aabed", "flat", "Menlo.ttc"),
    Theme("#e8e1cd", "#f6eedd", "#fdfbf2", "#b8aa93", "#40362b", "#8a533b", "round", "Geneva.ttf"),
    Theme("#0c1812", "#23352c", "#07150d", "#3c6355", "#c6e8ca", "#72996b", "bevel", "LucidaGrande.ttc"),
)

WORDS = (
    "Quality", "Selection", "Path", "Browse", "Start", "Include", "Settings", "Source",
    "Choose", "Cancel", "Next", "Display", "Render", "Filter", "Geometry", "Options",
    "Opacity", "Channels", "Destination", "Mode", "Custom", "Width", "Length", "Profile",
)
CONTROL_TYPES = (
    "button", "checkBox", "radioButton", "popUpButton", "textField", "slider", "progressBar",
)


@lru_cache(maxsize=80)
def font(name, size):
    return ImageFont.truetype("/System/Library/Fonts/" + name, size)


class Panel:
    def __init__(self, rng, theme):
        self.rng = rng
        self.theme = theme
        self.size = rng.choice((272, 320, 384, 448, 480, 520))
        self.scale = rng.uniform(0.8, 1.55) * (self.size / 384) ** 0.38
        self.line = max(1, round(self.scale))
        self.image = Image.new("RGB", (self.size, self.size), theme.background)
        self.draw = ImageDraw.Draw(self.image)
        self.text_font = font(theme.font, max(8, round(self.scale * rng.uniform(10, 13))))
        self.annotations = []

    def points(self, n):
        return max(1, round(n * self.scale))

    def annotation(self, label, box):
        left, top, right, bottom = box
        self.annotations.append({
            "label": label,
            "coordinates": {
                "x": (left + right) / 2,
                "y": (top + bottom) / 2,
                "width": right - left,
                "height": bottom - top,
            },
        })

    def text(self, x, cy, text, color=None):
        self.draw.text((x, cy), text, anchor="lm", font=self.text_font, fill=color or self.theme.text)

    def enclosure(self, box, recessed=False):
        t = self.theme
        fill = t.well if recessed else t.surface
        if t.form == "round":
            self.draw.rounded_rectangle(box, radius=self.points(4), fill=fill, outline=t.border, width=self.line)
        else:
            self.draw.rectangle(box, fill=fill, outline=t.border, width=self.line)
            if t.form == "bevel":
                x, y, r, b = box
                highlight, shadow = t.well, t.border
                if recessed:
                    highlight, shadow = shadow, highlight
                self.draw.line([(x, b), (x, y), (r, y)], fill=highlight, width=self.line)
                self.draw.line([(x, b), (r, b), (r, y)], fill=shadow, width=self.line)

    def glyph(self, cx, cy, n, kind=None):
        t = self.theme
        d = self.draw
        kind = kind if kind is not None else self.rng.randrange(9)
        n = max(n, 3)
        if kind == 0:
            d.ellipse((cx - n, cy - n, cx + n // 2, cy + n // 2), outline=t.text, width=self.line)
            d.line([(cx + n // 2, cy + n // 2), (cx + n, cy + n)], fill=t.text, width=self.line)
        elif kind == 1:
            d.rectangle((cx - n, cy - n // 2, cx + n, cy + n // 2), outline=t.text, width=self.line)
            d.line([(cx - n, cy - n // 2), (cx - n // 2, cy - n), (cx, cy - n), (cx + n // 3, cy - n // 2)],
                   fill=t.text, width=self.line)
        elif kind == 2:
            d.polygon([(cx - n, cy - n), (cx + n, cy), (cx - n, cy + n)], fill=t.text)
        elif kind == 3:
            d.ellipse((cx - n, cy - n, cx + n, cy + n), outline=t.text, width=self.line)
            d.line([(cx - n // 2, cy), (cx + n // 2, cy)], fill=t.text, width=self.line)
        elif kind == 4:
            d.rectangle((cx - n, cy - n, cx + n, cy + n), outline=t.text, width=self.line)
            d.line([(cx - n, cy), (cx + n, cy)], fill=t.text, width=self.line)
        elif kind == 5:
            d.line([(cx - n, cy), (cx + n, cy)], fill=t.text, width=self.line)
            d.line([(cx, cy - n), (cx, cy + n)], fill=t.text, width=self.line)
        elif kind == 6:
            d.line([(cx - n, cy - n), (cx + n, cy + n)], fill=t.text, width=self.line)
            d.line([(cx + n, cy - n), (cx - n, cy + n)], fill=t.text, width=self.line)
        elif kind == 7:
            d.rectangle((cx - n, cy - n, cx + n, cy + n), outline=t.text, width=self.line)
            d.rectangle((cx - n // 2, cy, cx + n // 2, cy + n), fill=t.text)
        else:
            d.arc((cx - n, cy - n, cx + n, cy + n), 15, 285, fill=t.text, width=self.line)
            d.polygon([(cx - n, cy - n // 2), (cx - n, cy), (cx, cy - n // 2)], fill=t.text)

    def control(self, role, x, cy, available):
        r, d, t = self.rng, self.draw, self.theme
        p = self.points
        word = r.choice(WORDS)
        radius = p(r.uniform(5, 9))
        if role in ("checkBox", "radioButton"):
            box = (x, cy - radius, x + radius * 2, cy + radius)
            left, top, right, bottom = box
            if role == "radioButton":
                d.ellipse(box, fill=t.well, outline=t.border, width=self.line)
                if r.random() < 0.55:
                    inset = max(2 * self.line, radius // 2)
                    d.ellipse((left + inset, top + inset, right - inset, bottom - inset), fill=t.accent)
            else:
                self.enclosure(box, recessed=r.random() < 0.7)
                if r.random() < 0.55:
                    d.line([(x + radius // 3, cy), (x + radius * 3 // 4, cy + radius // 2),
                            (x + radius * 5 // 3, cy - radius // 2)], fill=t.accent, width=p(2))
            if r.random() < 0.91:
                self.text(right + p(r.randint(3, 9)), cy, word)
        elif role in ("slider", "progressBar"):
            width = min(available - p(18), p(r.randint(63, 155)))
            x += p(r.randint(0, 8))
            y = cy - p(r.uniform(1.5, 4.5))
            height = (cy - y) * 2
            track = (x, y, x + width, y + height)
            d.rounded_rectangle(track, radius=min(p(4), height // 2), fill=t.border)
            fraction = r.uniform(0.08, 0.92)
            pos = x + round(fraction * width)
            d.rounded_rectangle((x, y, pos, y + height), radius=min(p(4), height // 2), fill=t.accent)
            if role == "slider":
                thumb = (pos - radius, cy - radius, pos + radius, cy + radius)
                if r.random() < 0.55:
                    d.ellipse(thumb, fill=t.surface, outline=t.text, width=self.line)
                else:
                    self.enclosure(thumb)
                box = (x, cy - radius, x + width, cy + radius)
            else:
                box = track
            if available - width > p(34) and r.random() < 0.72:
                self.text(x + width + p(5), cy, str(round(fraction * 100)) + "%")
        else:
            height = p(r.randint(17, 29))
            width = min(available, p(r.randint(56, 146)))
            icon = role == "button" and r.random() < 0.42
            if icon:
                width = p(r.randint(16, 34))
            box = (x, cy - height // 2, x + width, cy + height // 2)
            if not icon or r.random() < 0.64:
                self.enclosure(box, recessed=role == "textField")
            if icon:
                self.glyph(x + width // 2, cy, min(width, height) * 3 // 10)
            elif role == "popUpButton":
                self.text(x + p(5), cy, word)
                arrow_x = x + width - p(10)
                n = p(r.randint(2, 4))
                if r.random() < 0.5:
                    d.rectangle((arrow_x - p(6), box[1] + self.line, box[2] - self.line, box[3] - self.line),
                                fill=t.border)
                d.polygon([(arrow_x - n, cy - n // 2), (arrow_x + n, cy - n // 2), (arrow_x, cy + n)], fill=t.text)
            elif role == "textField":
                if r.random() < 0.62:
                    self.text(x + p(4), cy, r.choice((word, "Untitled", "12.5", "0.00", "Sample", "/tmp/demo")))
                if r.random() < 0.20:
                    caret_x = x + p(4)
                    d.line([(caret_x, box[1] + p(4)), (caret_x, box[3] - p(4))], fill=t.text, width=self.line)
            else:
                self.text(x + max(p(3), (width - int(self.text_font.getlength(word))) // 2), cy, word)
        self.annotation(role, box)

    def render(self, toolbar, empty):
        p, r, t = self.points, self.rng, self.theme
        margin = max(p(9), self.size // r.randint(12, 22))
        spacing = p(r.randint(24, 41))
        y = margin + spacing // 2
        if r.random() < 0.58:
            self.draw.rectangle((0, 0, self.size, y + p(7)), fill=t.surface)
            self.text(margin, y, r.choice(WORDS))
            y += spacing
        if toolbar:
            x = margin
            cy = y + p(4)
            count = r.randint(3, 9)
            for _ in range(count):
                side = p(r.randint(13, 28))
                if x + side >= self.size - margin:
                    break
                box = (x, cy - side // 2, x + side, cy + side // 2)
                interactive = not empty and r.random() < 0.76
                if interactive and r.random() < 0.65:
                    self.enclosure(box)
                self.glyph(x + side // 2, cy, side // 3)
                if interactive:
                    self.annotation("button", box)
                x += side + p(r.randint(3, 12))
            y += spacing
        columns = 2 if r.random() < 0.65 else 1
        width = (self.size - margin * 2) // columns
        while y + spacing // 2 < self.size - margin:
            for i in range(columns):
                x = margin + i * width + p(r.randint(0, 12))
                if empty or r.random() < 0.24:
                    if r.random() < 0.68:
                        self.text(x, y, r.choice(WORDS))
                    elif r.random() < 0.60:
                        self.draw.line([(x, y), (x + width - p(15), y)], fill=t.border, width=self.line)
                else:
                    self.control(r.choice(CONTROL_TYPES), x, y, width - p(16))
            y += spacing
        return self.image


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--count", type=int, default=640)
    parser.add_argument("--validation", action="store_true")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    rng = random.Random(6921 if args.validation else 2705)
    themes = THEMES[-2:] if args.validation else THEMES[:-2]
    rows = []
    for index in range(args.count):
        panel = Panel(rng, rng.choice(themes))
        name = f"panel-{index:04}.png"
        panel.render(toolbar=rng.random() < 0.61, empty=rng.random() < 0.06).save(args.output / name)
        rows.append({"imagefilename": name, "annotation": panel.annotations})
    (args.output / "annotations.json").write_text(json.dumps(rows) + "\n")


if __name__ == "__main__":
    main()
