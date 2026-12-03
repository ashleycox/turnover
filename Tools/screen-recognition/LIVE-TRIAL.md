# Live recognition trial

Build the branch, then give the locally built `turnover-coretest` executable to the trial wrapper. The process running the probe needs macOS Accessibility, Screen Recording and permission to post input events. The wrapper brings a new fixture app to the foreground. The probe exercises TurnOver’s real live recognition session and stops if the fixture loses the foreground. It leaves any running TurnOver app and VoiceOver alone.

```sh
build=${TURNOVER_BUILD:-$HOME/Library/Developer/TurnOver/build}
python3 Tools/screen-recognition/run-live-fixture.py "$build/release/turnover-coretest"
python3 Tools/screen-recognition/run-live-fixture.py "$build/release/turnover-coretest" --mode native
python3 Tools/screen-recognition/run-live-fixture.py "$build/release/turnover-coretest" --mode hybrid
python3 Tools/screen-recognition/run-live-fixture.py "$build/release/turnover-coretest" --check popup
python3 Tools/screen-recognition/run-live-fixture.py "$build/release/turnover-coretest" --check resize
```

Canvas mode draws its controls in one AppKit view with no actionable accessibility children. Native mode uses AppKit controls. Hybrid mode adds a real AppKit button to the canvas. Each mode has two windows in the same process. Use `--dark` to repeat a trial with dark appearance or `--check radio` to replay one check.

Glyph mode draws a row of unlabelled icons, including a decorative copy of an actionable glyph. Use the model compiled into the local developer app:

```sh
python3 Tools/screen-recognition/run-live-fixture.py "$build/release/turnover-coretest" --mode glyphs \
  --control-model "$build/TurnOver Developer.app/Contents/Resources/VisualControls.mlmodelc"
```

The glyph trial checks that both marks are navigable with no click target before activation. A real toolbar glyph draws a hover background, receives exactly one click after the hover, and retains the reading cursor. The decorative glyph draws no hover background. The probe requests activation and checks that TurnOver refuses it without sending a click. Run this case in the default light appearance.

The canvas and hybrid resize check moves the same window, changes the size and letterboxing of its drawn guest surface, and restores its original size. It checks that TurnOver retains the reading cursor, publishes the new target bounds, and delivers one click and one observed checkbox change at the new position.

The wrapper reports the path of each trial’s output. `ledger.json` contains window identities and observable control state, with window-specific action receipts. `probe.txt` contains the probe assertions and timings. The application writes its ledger atomically and acknowledges control requests with `lastCommand`. Event receipts use `uptimeNanoseconds` from the same boot clock available to the probe.

## Inspect the drawing without opening a live window

The fixture can also render its own view offscreen. Pass the resulting directory to the offline detector for role and geometry diagnostics.

```sh
scratch=$(mktemp -d "${TMPDIR%/}/turnover-live-fixture.XXXXXXXX")
app=$(Tools/screen-recognition/build-live-fixture.sh "$scratch")
"$app/Contents/MacOS/TurnOverScreenFixture" --render "$scratch/frames"
"$build/release/turnover-coretest" --live-screen-fixtures "$scratch/frames"
"$build/release/turnover-coretest" --live-screen-fixtures "$scratch/frames" --with-detail
"$build/release/turnover-coretest" --live-screen-fixtures "$scratch/frames" --with-accurate-detail
```

The second command runs the bounded live detail pass and reports its combined time with the initial scan. The last command adds the accurate OCR experiment used for offline comparison. In the live session the first tree is available while fast OCR rereads selected regions in the background.

The offscreen frames include a letterboxed guest surface in each appearance. The offline command has no popup context, so the open-menu frames show what ordinary detection can find before the live session supplies the opener. The live trial checks capture, navigation and control actions. The hardware keyboard tap, braille display and VoiceOver handover still need an installed-app trial.
