#!/bin/zsh
# Runs YapNoteTextViewHostedTests: the text view Yap's notes are written in, with a real
# input method's marked text and real scrolling, on an iOS Simulator. And
# YapNotesModelHostedTests: the notes of the app itself, as Privacy Lock comes and goes.
#
#   ios/YapNotesTests/run-on-simulator.sh <derived-data> [<simulator-udid>]
#
# <derived-data> is the -derivedDataPath of a Debug build of the Yap scheme for the
# simulator, which is where YapCore comes from. The simulator must be booted. Without a
# udid, the booted one is used. The tests leave nothing on disk.
set -euo pipefail

if (( $# < 1 )); then
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
  exit 64
fi

ios="${0:A:h:h}"
products="${1:A}/Build/Products/Debug-iphonesimulator"
udid="${2:-booted}"

if [[ ! -f "$products/YapCore.o" || ! -d "$products/YapCore.swiftmodule" ]]; then
  print -u2 "No YapCore in $products. Build the Yap scheme for the simulator first."
  exit 66
fi

sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
platform="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)"
work="$(mktemp -d "${${TMPDIR:-/tmp}%/}/yap-notes-XXXXXX")"
trap 'rm -rf "$work"' EXIT

bundle="$work/YapNotesTests.xctest"
mkdir -p "$bundle" "$work/home"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>YapNotesTests</string>
<key>CFBundleIdentifier</key><string>com.yap-dictate.ios.notes-tests</string>
<key>CFBundleName</key><string>YapNotesTests</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST

xcrun --sdk iphonesimulator swiftc \
  -swift-version 5 -target "$(uname -m)-apple-ios17.0-simulator" -sdk "$sdk" \
  -parse-as-library -module-name YapNotesTests -Onone \
  -I "$products" \
  -F "$platform/Developer/Library/Frameworks" -I "$platform/Developer/usr/lib" \
  -L "$platform/Developer/usr/lib" \
  -Xlinker -rpath -Xlinker "$platform/Developer/Library/Frameworks" \
  -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
  -emit-library -o "$bundle/YapNotesTests" \
  "$ios/YapNotesTests/YapNoteTextViewHostedTests.swift" \
  "$ios/YapNotesTests/YapNotesModelHostedTests.swift" \
  "$ios/Yap/Services/YapNotesModel.swift" \
  "$ios/Yap/Views/YapNoteTextView.swift" \
  "$products/YapCore.o"
codesign --force --sign - "$bundle" 2>/dev/null

SIMCTL_CHILD_CFFIXED_USER_HOME="$work/home" \
  xcrun simctl spawn "$udid" "$platform/Developer/Library/Xcode/Agents/xctest" "$bundle"
