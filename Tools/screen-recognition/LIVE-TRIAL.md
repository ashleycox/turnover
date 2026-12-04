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
without sending a click. The trial also reads the toolbar glyph’s visible tooltip without clicking. When the
reader returns to the same glyph, its braille presentation includes the tooltip name. Run this case in the
default light appearance.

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

In the dark canvas, two adjacent selected rows had the same fill and the full-window OCR omitted one caption.
The scan now rereads the intervening row when both horizontal dividers place it precisely. The fixture recorded
a single modifier click to extend the selection. TurnOver read both selected rows and then selected one row
from a cleared list. The original 2× frames replayed both selection states, and an isolated 1× crop recovered
the omitted caption.

Some real 1× captures lost both selected captions and the list outline in the whole-window Vision pass.
While the cursor is in a previously recognised visual list, the fallback measures all four rails and each
divider in the current frame and rereads the captions in separate strips. It also reads fresh highlights
and hit regions. The native selected capture, the 1× selected capture and two 1× cleared captures each
passed three consecutive rereads. Missing rails, missing dividers, changed captions and ambiguous matches
all caused the fallback to stop.

The full dark trial also kept the reading cursor with the app's single Tab and its new text-field focus.
When a redraw left the resized stream at its previous density, an independent capture verified the same
checkbox before the test posted one click at its new position. The fixture and TurnOver both observed the
unchecked state. The hybrid trial verified the resized target in a window that also supplies native AX controls.
In the native trial, AX reported a 162-point-wide checkbox that included its caption. The cover obscured the
mark and left the middle of the AX rectangle exposed. The visibility check refused the activation. The fixture
kept its checkbox state and confirmed that the stored reading item survived switching back to the original window
with a fresh target identity.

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

## Full-window checks on 4 December 2026

On arm64 macOS 27.2.1, a Blender window captured at 3,456 × 2,000 pixels retained the Projection glyph that
disappeared in the 2,559 × 1,480-pixel stream. TurnOver's projection press changed the public test scene
from perspective to orthographic in about 97 ms after input. A second recognition press returned it to
perspective in about 36 ms. Blender's own viewport state supplied both receipts. A transient redraw
displaced the reading cursor in the first trial. The session now keeps its reading place while a fresh
neighbourhood scan looks for the same control. A repeat trial completed both presses in the same session
and retained the reading ID through both redraws. The reverse press waited for a fresh visual observation
of the viewport glyph, then sent one separate activation. The test scene file had the same bytes before and after.
An overlapping build and test run delayed the nearby reread beyond the original effect deadline. TurnOver now
keeps the cursor through that bounded reread. The same concurrent trial then completed both projection changes.

Wine's desktop-independent WinMerge Options capture contained a scaled copy of the parent window with a
transparent margin. Capturing the single dialog through a display filter recovered all seven reviewed
checkbox marks and their states. WinMerge independently confirmed that TurnOver unchecked **Automatically
verify paths in Open dialog**, with the six other settings unchanged. The focused redraw added a stippled
caption border and drew the previously checked square as an empty mark. The checkbox recheck now measures
the caption inside that border and reads the square independently. In the same-session round trip,
TurnOver reported “not checked” and “checked” with the same reading ID. It submitted speech about 877 ms
and 484 ms after posting the inputs. Win32 independently verified both states and all six neighbouring
settings.

The ReactOS LiveCD setup used an 800 × 600 guest framebuffer. The recogniser recovered the language and
keyboard selectors from their rails and arrow. With the corresponding selector as an anchor it read
the visible options and followed the language highlight from **English (United States)** to **English
(Zimbabwe)**. The keyboard list yielded eight visible options and identified the highlighted **Canadian
Multilingual Standard**. The same six frames had no slider hit regions on the decorative background.
Windowed QEMU draws the guest pointer into the captured image. Its pointer could cover the arrow before
dispatch. The guest accepted a mouse event sent directly to the measured position while the pointer was
away. That click path is restricted to a measured selector or a row in its independently measured panel.
In the actual 400-point-wide Cocoa guest window, TurnOver opened the list, found 15 visible options,
verified the highlighted Zimbabwe row and accepted it with Return. It returned to the same reading
item and read the changed value. Guest framebuffer captures independently confirmed the open list and
the closed picker showing **English (Zimbabwe)**.

Fast Vision OCR rereads the bounded bitmap rows together after the recogniser locates them. The saved
guest replay read 15 complete language rows and eight keyboard rows from their original drawn positions.
It follows the highlight at the captured scale, including the same 800-pixel image mapped to 400 points.
Some closed values still have OCR substitutions. The option captions in the replay take about 25 to
39 ms end to end after the initial Vision setup.

The Godot editor under Wine and OpenGL exposed six dock tabs and their observed selection through the
relationship between the tab and its pane. These tabs are read-only. Held-out Blender, OrcaSlicer and
WinMerge frames produced no extra tabs. The warmed geometry check took 1.6 to 6.7 ms on these windows.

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
