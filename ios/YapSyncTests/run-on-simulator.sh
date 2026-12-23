#!/bin/zsh
# Runs YapSyncManagerPairingTests (what makes Yap forget a paired Mac, and what does not) and
# YapArtworkCacheTests (which covers are kept, and for whom) on an iOS Simulator.
#
#   ios/YapSyncTests/run-on-simulator.sh <derived-data> [<simulator-udid>]
#
# <derived-data> is the -derivedDataPath of a Debug build of the Yap scheme for the
# simulator, which is where YapCore comes from. The simulator must be booted. Without a
# udid, the booted one is used.
#
# The sync manager is compiled here, next to the tests, into one test bundle: it is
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
work="$(mktemp -d "${${TMPDIR:-/tmp}%/}/yap-sync-tests-XXXXXX")"
trap 'rm -rf "$work"' EXIT

bundle="$work/YapSyncTests.xctest"
mkdir -p "$bundle" "$work/home"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>YapSyncTests</string>
<key>CFBundleIdentifier</key><string>com.yap-dictate.ios.sync-tests</string>
<key>CFBundleName</key><string>YapSyncTests</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST

xcrun --sdk iphonesimulator swiftc \
  -swift-version 5 -target "$(uname -m)-apple-ios17.0-simulator" -sdk "$sdk" \
  -parse-as-library -module-name YapSyncTests -Onone \
  -I "$products" \
  -F "$platform/Developer/Library/Frameworks" -I "$platform/Developer/usr/lib" \
  -L "$platform/Developer/usr/lib" \
  -Xlinker -rpath -Xlinker "$platform/Developer/Library/Frameworks" \
  -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
  -emit-library -o "$bundle/YapSyncTests" \
  "$ios/YapSyncTests/YapSyncManagerPairingTests.swift" \
  "$ios/YapSyncTests/YapArtworkCacheTests.swift" \
  "$ios/YapSyncTests/AppStandIns.swift" \
  "$ios/Yap/Services/YapSyncManager.swift" \
  "$ios/Yap/Services/YapMacComputeClient.swift" \
  "$ios/Yap/Services/YapArtworkCache.swift" \
  "$ios/Yap/Services/YapResourceMonitor.swift" \
  "$products/YapCore.o" "$products/YapTelemetry.o"
codesign --force --sign - "$bundle" 2>/dev/null

SIMCTL_CHILD_CFFIXED_USER_HOME="$work/home" \
  xcrun simctl spawn "$udid" "$platform/Developer/Library/Xcode/Agents/xctest" "$bundle"
