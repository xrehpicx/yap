#!/bin/zsh
# Runs YapRemoteMacServiceTests: the service that follows the paired Macs, on an iOS
# Simulator.
#
#   ios/YapRemoteMacTests/run-on-simulator.sh <derived-data> [<simulator-udid>]
#
# <derived-data> is the -derivedDataPath of a Debug build of the Yap scheme for the
# simulator, which is where YapCore comes from. The simulator must be booted. Without a
# udid, the booted one is used.
#
# The service is compiled here, next to the tests, into one test bundle: it is
# in the app's target and in no test target. The tests keep their store in a home folder
# of this run, which goes when it ends.
set -euo pipefail

if (( $# < 1 )); then
  sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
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
work="$(mktemp -d "${${TMPDIR:-/tmp}%/}/yap-remote-mac-XXXXXX")"
trap 'rm -rf "$work"' EXIT

bundle="$work/YapRemoteMacTests.xctest"
mkdir -p "$bundle" "$work/home"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>YapRemoteMacTests</string>
<key>CFBundleIdentifier</key><string>com.yap-dictate.ios.remote-mac-tests</string>
<key>CFBundleName</key><string>YapRemoteMacTests</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST

xcrun --sdk iphonesimulator swiftc \
  -swift-version 5 -target "$(uname -m)-apple-ios17.0-simulator" -sdk "$sdk" \
  -parse-as-library -module-name YapRemoteMacTests -Onone \
  -I "$products" \
  -F "$platform/Developer/Library/Frameworks" -I "$platform/Developer/usr/lib" \
  -L "$platform/Developer/usr/lib" \
  -Xlinker -rpath -Xlinker "$platform/Developer/Library/Frameworks" \
  -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
  -emit-library -o "$bundle/YapRemoteMacTests" \
  "$ios/YapRemoteMacTests/YapRemoteMacServiceTests.swift" \
  "$ios/Yap/Services/YapRemoteMacSessionService.swift" \
  "$ios/Shared/YapLiveActivityAttributes.swift" \
  "$products/YapCore.o"
codesign --force --sign - "$bundle" 2>/dev/null

SIMCTL_CHILD_CFFIXED_USER_HOME="$work/home" \
  xcrun simctl spawn "$udid" "$platform/Developer/Library/Xcode/Agents/xctest" "$bundle"
