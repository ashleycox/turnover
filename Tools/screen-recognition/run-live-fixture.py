#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Run the production live recognition trial against one isolated fixture instance."""

import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import time


def read_json(path):
    try:
        return json.loads(path.read_bytes())
    except (OSError, ValueError):
        return {}


def request_quit(directory):
    ledger = read_json(directory / "ledger.json")
    if "pid" not in ledger:
        return
    control = directory / "control.json"
    serial = max(ledger.get("lastCommand", 0), read_json(control).get("serial", 0)) + 1
    temporary = directory / "quit.json"
    temporary.write_text(json.dumps({"operation": "quit", "serial": serial, "window": "primary"}))
    temporary.replace(control)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("coretest", type=Path, help="The branch's turnover-coretest executable")
    parser.add_argument("--mode", choices=("canvas", "native", "hybrid", "glyphs"), default="canvas")
    parser.add_argument("--dark", action="store_true")
    parser.add_argument("--control-model", type=Path, help="Use this compiled model during the trial")
    parser.add_argument("--check", help="Run one probe check, such as popup or volume")
    options = parser.parse_args()
    coretest = options.coretest.resolve()
    if not coretest.is_file():
        parser.error(f"missing executable: {coretest}")

    directory = Path(tempfile.mkdtemp(prefix="turnover-live-fixture.")).resolve()
    print(f"Fixture ledger and probe output: {directory}", flush=True)
    builder = Path(__file__).with_name("build-live-fixture.sh")
    app = subprocess.check_output([builder, directory], text=True).strip()
    binary = Path(app) / "Contents" / "MacOS" / "TurnOverScreenFixture"
    arguments = [binary, "--mode", options.mode,
                 "--ledger", directory / "ledger.json", "--control", directory / "control.json"]
    if options.dark:
        arguments.append("--dark")
    with (directory / "fixture.txt").open("w") as output:
        fixture = subprocess.Popen(arguments, stdout=output, stderr=subprocess.STDOUT)
    try:
        deadline = time.monotonic() + 10
        last_bounds = None
        stable_since = time.monotonic()
        while fixture.poll() is None and time.monotonic() < deadline:
            ledger = read_json(directory / "ledger.json")
            primary = ledger.get("windows", {}).get("primary", {})
            bounds = primary.get("bounds") if ledger.get("front") == "primary" and primary.get("windowID", 0) > 0 else None
            if bounds != last_bounds:
                last_bounds = bounds
                stable_since = time.monotonic()
            if bounds is not None and time.monotonic() - stable_since >= 0.25:
                break
            time.sleep(0.05)
        else:
            print("The fixture did not open its primary window.")
            return 1

        log = directory / "probe.txt"
        command = [coretest, "--exercise-live-screen", directory]
        if options.control_model:
            command += ["--control-model", options.control_model.resolve()]
        if options.check:
            command += ["--live-screen-check", options.check]
        with log.open("w") as output:
            try:
                process = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, timeout=150)
            except subprocess.TimeoutExpired:
                print(log.read_text(errors="replace"), end="")
                print("The live probe timed out.")
                return 1
        print(log.read_text(errors="replace"), end="")
        return process.returncode
    finally:
        request_quit(directory)
        try:
            fixture.wait(timeout=3)
        except subprocess.TimeoutExpired:
            fixture.terminate()
            try:
                fixture.wait(timeout=3)
            except subprocess.TimeoutExpired:
                fixture.kill()
                fixture.wait()


if __name__ == "__main__":
    raise SystemExit(main())
