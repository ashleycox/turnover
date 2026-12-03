#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Record native widget transitions in an isolated Xvfb display."""

import argparse
from base64 import b64encode
from io import BytesIO
import json
from pathlib import Path


PHASES = ("before", "focus", "hover", "after")


def save(output, sequence, phase, image, box, value):
    name = f"{sequence['id']}-{phase}.png"
    image.convert("RGB").save(output / name)
    sequence["frames"][phase] = {"image": name, "rect": list(box), "value": value}


def record(args, panel, identity, role, kind, caption, read, focus, hover, activate):
    sequence = {"id": identity, "family": args.toolkit, "session": args.session,
                "split": args.split, "source": "isolated-native-widget",
                "panel": panel, "role": role, "kind": kind, "label": caption, "frames": {}}
    for phase, event in zip(PHASES, (None, focus, hover, activate)):
        if event:
            event()
        image, rect, value = read()
        save(args.output, sequence, phase, image, rect, value)
    return sequence


def capture_qt(args):
    from PyQt6 import QtCore as C, QtGui as G, QtWidgets as Q
    from PyQt6.QtTest import QTest
    from qt6_capture import apply_palette, make_window, qt_image, target_box

    app = Q.QApplication([])
    app.setQuitOnLastWindowClosed(False)
    keys = C.Qt.Key
    rows = []

    def settle():
        app.processEvents()
        app.sync()
        QTest.qWait(18)

    for theme in ("fusion", "windows", "midnight", "sage"):
        apply_palette(app, theme)
        for page in range(3):
            state = (page + ("fusion", "windows", "midnight", "sage").index(theme)) % 3
            app.setFont(G.QFont("DejaVu Sans Mono" if state == 2 else "DejaVu Sans", 8 + state * 2))
            window, widgets = make_window(theme, page, state)
            window.setFocusPolicy(C.Qt.FocusPolicy.StrongFocus)
            window.show()
            window.activateWindow()
            settle()
            decoration = Q.QLabel(window)
            for checkbox, role, _ in widgets:
                if role == "checkBox":
                    source = target_box(checkbox)
                    decoration.setPixmap(checkbox.grab(source))
                    decoration.setGeometry(window.width() - source.width() - 12, 8, source.width(), source.height())
                    decoration.show()
                    widgets.append((decoration, "background", "Copied checkbox glyph"))
                    break
            for index, (widget, role, caption) in enumerate(widgets):
                panel = f"{theme}-{page}"
                identifier = f"qt6-{panel}-{index:02d}"
                count = [0]
                if isinstance(widget, Q.QPushButton) or isinstance(widget, Q.QToolButton):
                    def pressed():
                        count[0] += 1
                    widget.clicked.connect(pressed)
                kind = ("decoration" if role == "background" else "readOnly" if role == "progressBar"
                        else "enabled" if widget.isEnabled() else "disabled")
                window.setFocus()
                QTest.mouseMove(window, C.QPoint(window.width() - 3, 3))

                def value():
                    if isinstance(widget, Q.QCheckBox):
                        return {0: "unchecked", 1: "mixed", 2: "checked"}[widget.checkState().value]
                    if isinstance(widget, Q.QRadioButton):
                        return "checked" if widget.isChecked() else "unchecked"
                    if isinstance(widget, Q.QComboBox):
                        return widget.currentText()
                    if isinstance(widget, Q.QLineEdit):
                        return widget.text()
                    if isinstance(widget, Q.QTextEdit):
                        return widget.toPlainText()
                    if isinstance(widget, (Q.QSlider, Q.QProgressBar)):
                        return widget.value()
                    return count[0] if role == "button" else None

                def read():
                    settle()
                    rect = target_box(widget)
                    position = widget.mapTo(window, rect.topLeft())
                    box = (position.x(), position.y(), rect.width(), rect.height())
                    return qt_image(window), box, value()

                def activate():
                    if role == "slider":
                        QTest.keyClick(widget, keys.Key_Right)
                        QTest.keyClick(widget, keys.Key_Right)
                    elif role == "popUpButton":
                        direction = keys.Key_Down if widget.currentIndex() < widget.count() - 1 else keys.Key_Up
                        QTest.keyClick(widget, direction)
                    elif role == "textField":
                        QTest.keyClicks(widget, " A")
                    else:
                        QTest.mouseClick(widget, C.Qt.MouseButton.LeftButton, pos=target_box(widget).center())

                rows.append(record(args, panel, identifier, role, kind, caption, read, widget.setFocus,
                                   lambda: QTest.mouseMove(widget, target_box(widget).center()), activate))
            window.close()
    return rows


def capture_tk(args):
    import tkinter as tk
    from tkinter import ttk
    from tk_capture import capture_window, make_window, native_region

    root = tk.Tk()
    rows = []
    for theme in ("clam", "alt", "default", "classic"):
        for pane in range(2):
            widgets, _ = make_window(root, theme, pane, (pane + 2) % 3)
            first_image, first_boxes = capture_window(root, widgets)
            left, top, width, height = next(box for label, box, _ in first_boxes if label == "checkBox")
            image_data = BytesIO()
            first_image.crop((left, top, left + width, top + height)).save(image_data, format="PNG")
            copied = tk.PhotoImage(data=b64encode(image_data.getvalue()), format="png")
            decoration = ttk.Label(root, image=copied, padding=0)
            decoration.place(relx=1, x=-12, y=8, anchor="ne")
            widgets.append((decoration, "background", "Copied checkbox glyph"))
            root.update()
            for index, (widget, role, caption) in enumerate(widgets):
                panel = f"{theme}-{pane}"
                identifier = f"ttk-{panel}-{index:02d}"
                count = [0]
                if isinstance(widget, ttk.Button):
                    def pressed():
                        count[0] += 1
                    widget.configure(command=pressed)
                disabled = isinstance(widget, ttk.Widget) and "disabled" in widget.state()
                kind = ("decoration" if role == "background" else "readOnly" if role == "progressBar"
                        else "disabled" if disabled else "enabled")
                root.focus_force()
                root.event_generate("<Motion>", x=root.winfo_width() - 3, y=3, warp=True)
                root.update()

                def value():
                    if isinstance(widget, (ttk.Checkbutton, ttk.Radiobutton)):
                        var = widget.getvar(widget.cget("variable"))
                        if isinstance(widget, ttk.Radiobutton):
                            return "checked" if str(var) == str(widget.cget("value")) else "unchecked"
                        return "checked" if root.tk.getboolean(var) else "unchecked"
                    if isinstance(widget, (ttk.Entry, ttk.Combobox, ttk.Scale)):
                        return widget.get()
                    if isinstance(widget, tk.Text):
                        return widget.get("1.0", "end-1c")
                    if role == "progressBar":
                        return widget.cget("value")
                    return count[0] if role == "button" else None

                def read():
                    image, boxes = capture_window(root, [(widget, role, caption)])
                    return image, boxes[0][1], value()

                def hover():
                    x, y, width, height = native_region(widget, role)
                    widget.event_generate("<Motion>", x=x + width // 2, y=y + height // 2, warp=True)

                def activate():
                    if disabled:
                        widget.event_generate("<ButtonPress-1>", x=8, y=8)
                        widget.event_generate("<ButtonRelease-1>", x=8, y=8)
                    elif role == "slider":
                        widget.event_generate("<KeyPress-Right>")
                        widget.event_generate("<KeyRelease-Right>")
                    elif role == "popUpButton":
                        widget.current((widget.current() + 1) % len(widget.cget("values")))
                    elif role == "textField":
                        widget.event_generate("<KeyPress-a>")
                        widget.event_generate("<KeyRelease-a>")
                    elif isinstance(widget, (ttk.Checkbutton, ttk.Radiobutton, ttk.Button)):
                        widget.invoke()
                    else:
                        widget.event_generate("<ButtonPress-1>", x=5, y=5)
                        widget.event_generate("<ButtonRelease-1>", x=5, y=5)

                rows.append(record(args, panel, identifier, role, kind, caption, read, widget.focus_force, hover, activate))
    root.destroy()
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("toolkit", choices=("qt6", "ttk"))
    parser.add_argument("split", choices=("train", "validation", "holdout"))
    parser.add_argument("session")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    rows = (capture_qt if args.toolkit == "qt6" else capture_tk)(args)
    (args.output / "sequences.json").write_text(json.dumps({"version": 1, "sequences": rows}, indent=2) + "\n")
    print(f"{args.toolkit}: {len(rows)} recorded sequences in {args.split}", flush=True)


if __name__ == "__main__":
    main()
