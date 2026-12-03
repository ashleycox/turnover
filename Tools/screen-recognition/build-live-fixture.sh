#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
if [ "$#" -ne 1 ]; then
    echo "usage: $0 <output-directory>" >&2
    exit 2
fi
mkdir -p "$1"
out=$(cd "$1" && pwd -P)
source_dir=$(cd "$(dirname "$0")" && pwd -P)
app="$out/TurnOver Screen Fixture.app"
mkdir -p "$app/Contents/MacOS"
xcrun swiftc -swift-version 6 -parse-as-library "$source_dir/InteractiveFixture.swift" -o "$app/Contents/MacOS/TurnOverScreenFixture"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>TurnOverScreenFixture</string>
  <key>CFBundleIdentifier</key><string>org.turnover.screen-fixture</string>
  <key>CFBundleName</key><string>TurnOver Screen Fixture</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app" >&2
printf '%s\n' "$app"
