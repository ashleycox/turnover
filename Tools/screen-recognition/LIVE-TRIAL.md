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

Glyph mode draws a row of unlabelled icons, a separate search glyph, and a decorative copy of an actionable glyph. Use the model compiled into the local developer app:

```sh
python3 Tools/screen-recognition/run-live-fixture.py "$build/release/turnover-coretest" --mode glyphs \
  --control-model "$build/TurnOver Developer.app/Contents/Resources/VisualControls.mlmodelc"
```

The glyph trial checks that the marks are navigable with no click target before activation. A toolbar glyph and
the separate search glyph each draw a hover background, receive exactly one click after the hover, and keep the
reading cursor. The decorative glyph draws no hover background. TurnOver refuses its requested activation
without sending a click. Run this case in the default light appearance.

The canvas and hybrid resize check moves the same window, changes the size and letterboxing of its drawn guest surface, and restores its original size. It checks that TurnOver retains the reading cursor, publishes the new target bounds, and delivers one click and one observed checkbox change at the new position.

Run `--check inspection` in canvas or hybrid mode to verify the inspector on a recognised slider and checkbox.
The probe checks that it reads the displayed value and available actions privately, keeps the reading cursor, and
drops a pending result when navigation moves to another control. It also checks that the pointer stays in place
and the fixture receives no input.

The wrapper reports the path of each trial’s output. `ledger.json` contains window identities and observable control state, with window-specific action receipts. `probe.txt` contains the probe assertions and timings. The application writes its ledger atomically and acknowledges control requests with `lastCommand`. Event receipts use `uptimeNanoseconds` from the same boot clock available to the probe.

For the checkbox trial, the probe times the verified frame, state publication and submission to the speech sink. The
fixture's own state receipt is the start of the state-to-speech measurement. The trial checks that a full publication
following the local update retains the cursor and does not repeat the announcement.

## Foreground checks on 3 December 2026

On arm64 macOS 27.2.1, the canvas probe published its first tree in 1,266 ms. The checkbox announcement arrived 1,413 ms after the activation command and 1,122 ms after the fixture recorded the checked state. Displayed and estimated slider updates took 495 ms and 476 ms respectively. The same run passed the dynamic popup, list selection, radio, inspection, text editing, resize and stale-target checks. The glyph probe sent one click each to a toolbar icon and an isolated magnifier after hover verification. The matching decorative mark received no click.

## Checkbox feedback on 4 December 2026

Three light canvas runs measured 152, 38 and 89 ms from the fixture recording the checked state to speech submission,
with a median of 89 ms. Command to speech took 495, 405 and 445 ms. Each run recorded one activation and one announcement
and retained the cursor through the full update. The local visual check took 0–6 ms. A changed caption, missing square
outline or ambiguous mark leaves the announcement to full recognition.

An explicitly requested press on an unverified icon can use a larger rounded highlight or a change to the glyph's ink.
These responses must remain local, clear when the pointer leaves and repeat when it returns. The window and pointer are
checked again before dispatch. An enclosed icon remains readable when its interaction cannot be verified.
An adjacent tooltip may coexist with a complete rectangular hover highlight whose four sides remain independently
visible. A tooltip by itself supplies no action evidence.

The recorded Blender Projection control met the reversible ink rule. A later tooltip changed the surrounding area
and was refused, as were the Move tool's tooltip-only response and a static version label. This replay verifies
visual evidence only. A second OrcaSlicer window rose above the scoped test window and the probe refused input.
The disposable UTM guest stayed stopped after both launch routes.

The final light canvas trial measured 117 ms from the checkbox state changing to speech submission. It also
verified that **Find nearby controls** kept the cursor and sent no input. On the final glyph trial, repeated
requests sent one click apiece to the toolbar control and isolated magnifier. The decoration received no input.

## Application keyboard and installer trials

The canvas `--check keyboard` trial on macOS 27.2.1 published its first tree in 426 ms. One Tab reached the
app and moved its focus and TurnOver’s reading cursor from Comment to Name. The fixture counted one Tab.
The full light canvas trial took 107 ms from the fixture changing the checkbox state to speech submission.
It also exercised the dynamic popup, observed list and radio selection, two slider value types, text editing,
inspection, resizing and restoration of the reading cursor after switching between two windows.

An ARM64 Debian installer ran in a disposable QEMU Cocoa window with no disk or network. A probe linked to the
production session used normal recognition navigation. Down selected the graphical installer entry, Up
returned to the initial entry with its original reading ID, and Return opened the text-mode language screen.
Independent window snapshots verified the moving menu highlight. The guest framebuffer showed the language
screen after activation. A later contrast reread of the same highlighted row recovered “English” from “En”
while preserving the list’s 36 entries and the highlight. Some boot menu labels still read with split glyphs.
In a second guest, application keyboard navigation sent Return on the highlighted language and the framebuffer
advanced to **Select your location**. The live window could still report the shorter “En” spelling.

On a FreeDOS QEMU Cocoa window, the scanner recovered all 11 checkbox marks at 360 × 232 points. The first
live pointer request reached QEMU and activated its normal mouse capture. A checkbox change through that host
pointer route remains unverified.

The isolated Wine WinMerge Options dialog held foreground through 17 live frames. TurnOver's reading tree
did not supply the reviewed checkbox at its measured location. An independent query confirmed all seven
WinMerge checkbox states stayed unchanged. The disposable Blender scene also stayed in Perspective mode
through the guarded attempt to operate its Projection glyph.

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

The offscreen frames include a letterboxed guest surface in each appearance. The offline command has no popup context, so the open-menu frames show what ordinary detection can find before the live session supplies the opener. The live fixture checks capture, navigation and control actions.

## Exercise the signed reader in a real window

Use the separate signed TurnOver Developer app with its macOS permissions and VoiceOver keyboard style. Open a
public sample in a disposable copy or profile of the app you are testing. Save the original reader and foreground
state. Capture the target window before the trial and record its PID, window ID and visible state.

```sh
trial=$(mktemp -d "${TMPDIR%/}/turnover-real-window.XXXXXXXX")
xcrun swiftc -parse-as-library -swift-version 6 Tools/screen-recognition/RealWindowKeys.swift \
  -o "$trial/real-window-keys"
"$trial/real-window-keys" --list "$pid"
"$trial/real-window-keys" "$pid" "$window" recognize
```

The helper posts the same Command-Control-Comma, E keys a user presses. Wait for the live recognition announcement
before using `next`, `previous` or `inspect`. Inspect uses Command-Control-Comma, O. Use `activate` after confirming the
reading cursor is on the intended control and that the sample action is reversible. For a slider, `interact`
starts adjustment, `left` or `right` changes its value, and `stop-interaction` returns to reading. In a text-mode
checklist, `up` and `down` move a recognised highlight, and `space` toggles the focused choice. The helper checks the
foreground PID and front window for every command. Close recognition with `recognize` again and restore the
original foreground and reader.

Keep the TurnOver log alongside independent before and after captures or an app state receipt. The log can
confirm the normal command path while keeping visually recognised item speech private. A recognised glyph,
hover response, or successful key dispatch alone cannot establish that the app changed state.
