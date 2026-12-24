#!/bin/zsh
# Runs YapKeyboardHostedLayoutTests, YapKeyboardStudioHostedTests, YapKeyboardNoteHostedTests
# and YapKeyboardTypingAPIHostedTests: Yap Keyboard's real controller, laid out the way the
# keyboard's host lays it out, on an iOS Simulator.
#
#   ios/YapKeyboardTests/run-on-simulator.sh <derived-data> [<simulator-udid>]
#
# <derived-data> is the -derivedDataPath of a Debug build of the Yap scheme for the
# simulator, which is where YapCore comes from:
#
#   xcodebuild -project ios/Yap.xcodeproj -scheme Yap -configuration Debug \
#     -destination 'generic/platform=iOS Simulator' -derivedDataPath <derived-data> \
#     CODE_SIGNING_ALLOWED=NO build
#
# The simulator must be booted. Without a udid, the booted one is used.
#
# The keyboards the tests make are on stores of the tests' own, in a folder of this run
# that goes when it ends. They are not on Yap's shared store: a process started on a
# simulator is handed the simulator's real App Group, the one a Yap installed there keeps
# its settings in. This script reads those settings before the tests and after, and fails
# if they are not the same.
#
# The keyboard's own sources are compiled here, next to the tests, into one test bundle.
# They are in no Xcode test target: `YapCoreTests` imports YapCore, and the keyboard's
# sources name some of their types as YapCore names its own.
# With them is one view of the app's, which the pad in Keyboard Haptics is made on.
set -euo pipefail

if (( $# < 1 )); then
  sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
  exit 64
fi

ios="${0:A:h:h}"
products="${1:A}/Build/Products/Debug-iphonesimulator"
udid="${2:-booted}"

# The sources of the YapKeyboard target, as `project.pbxproj` lists them.
sources=(
  Shared/YapTheme.swift
  Shared/YapKeyboardView.swift
  Shared/Keyboard/YapKeyboardFeedback.swift
  Shared/Keyboard/YapKeyboardSurfacePalette.swift
  Shared/Keyboard/YapKeycapRenderer.swift
  Shared/Keyboard/YapKeycapSculptor.swift
  Shared/Keyboard/YapKeyDeckSurfaceView.swift
  Shared/Keyboard/YapCalloutOverlayView.swift
  Shared/Keyboard/YapHoldSpaceCanvasView.swift
  Shared/Keyboard/YapDragAnimationOverlayView.swift
  Shared/Keyboard/YapBlankCanvasOverlayView.swift
  Shared/Keyboard/YapUITextCheckerAdapter.swift
  Shared/Keyboard/YapKeyboardTypingSession.swift
  Shared/Keyboard/YapKeyboardSurfaceController.swift
  Shared/Keyboard/YapKeyboardDrawerViews.swift
  Shared/Keyboard/YapReedStripView.swift
  Shared/Keyboard/YapReedController.swift
  Shared/Keyboard/YapKeyboardStudio.swift
  Shared/Keyboard/YapKeyboardProfiles.swift
  Shared/Keyboard/YapDeckGestures.swift
  Shared/Keyboard/YapCommandBarViews.swift
  Shared/Keyboard/YapKeycapCraftLayers.swift
  Shared/Keyboard/YapKeySwitchPlayer.swift
  Shared/Keyboard/YapCoreHapticsEngine.swift
  Shared/Keyboard/YapIncomingChipViews.swift
  Shared/Keyboard/YapMorphingWordView.swift
  Shared/Keyboard/YapEmojiRibbonView.swift
  Shared/Keyboard/YapEmojiSearchViews.swift
  Shared/Keyboard/YapEmojiPickerView.swift
  Shared/Keyboard/YapNoteBridge.swift
  Shared/Keyboard/YapNoteCardView.swift
  Shared/Keyboard/YapSilentTypingCoordinator.swift
  Shared/Keyboard/YapShorthandLane.swift
  Shared/Keyboard/YapSilentReceiptStrip.swift
  Shared/Keyboard/YapEyesFreeLane.swift
  Shared/Keyboard/YapPocketChipViews.swift
  Shared/Keyboard/YapReplyPadView.swift
  Shared/Keyboard/YapFollowUpBar.swift
  Shared/Keyboard/YapBurstOverlayView.swift
  Shared/Keyboard/YapSensorLane.swift
  Shared/Keyboard/YapBackbeatSensor.swift
  YapKeyboard/KeyboardViewController.swift
)

if [[ ! -f "$products/YapCore.o" || ! -d "$products/YapCore.swiftmodule" ]]; then
  print -u2 "No YapCore in $products. Build the Yap scheme for the simulator first:"
  sed -n '11,13p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 66
fi

sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
platform="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)"
work="$(mktemp -d "${TMPDIR:-/tmp}/yap-keyboard-hosted-XXXXXX")"
trap 'rm -rf "$work"' EXIT

bundle="$work/YapKeyboardTests.xctest"
mkdir -p "$bundle" "$work/home" "$work/stores"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>YapKeyboardTests</string>
<key>CFBundleIdentifier</key><string>com.yap-dictate.ios.keyboard-tests</string>
<key>CFBundleName</key><string>YapKeyboardTests</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST

xcrun --sdk iphonesimulator swiftc \
  -swift-version 5 -target "$(uname -m)-apple-ios17.0-simulator" -sdk "$sdk" \
  -parse-as-library -module-name YapKeyboardTests -Onone \
  -I "$products" \
  -F "$platform/Developer/Library/Frameworks" -I "$platform/Developer/usr/lib" \
  -L "$platform/Developer/usr/lib" \
  -Xlinker -rpath -Xlinker "$platform/Developer/Library/Frameworks" \
  -Xlinker -rpath -Xlinker "$platform/Developer/usr/lib" \
  -emit-library -o "$bundle/YapKeyboardTests" \
  "$ios/YapKeyboardTests/YapKeyboardHostedLayoutTests.swift" \
  "$ios/YapKeyboardTests/YapKeyboardStudioHostedTests.swift" \
  "$ios/YapKeyboardTests/YapKeyboardTypingAPIHostedTests.swift" \
  "$ios/YapKeyboardTests/YapKeyboardNoteHostedTests.swift" \
  "$ios/Yap/Views/YapSwipeKeepingView.swift" \
  "${sources[@]/#/$ios/}" \
  "$products/YapCore.o"
codesign --force --sign - "$bundle" 2>/dev/null

# What a Yap installed on this simulator keeps in its App Group of the things a keyboard
# saves: the keyboard's settings and Yap's own. One line for each file, with its hash.
data="$(xcrun simctl getenv "$udid" HOME)"
app_group_settings() {
  local group id
  local -a files
  for group in "$data"/Containers/Shared/AppGroup/*(N/); do
    id="$(plutil -extract MCMMetadataIdentifier raw \
      "$group/.com.apple.mobile_container_manager.metadata.plist" 2>/dev/null || true)"
    [[ "$id" == group.com.yap-dictate.app ]] || continue
    files=("$group"/YapShared/yap.shared.(keyboardPreferences|settings).v1.json(N))
    print -- "$group/YapShared: ${#files} of the settings files"
    (( ${#files} == 0 )) || shasum -a 256 "${files[@]}"
  done
}
before="$(app_group_settings)"

# The tests' stores are in `stores`. The home folder is this run's as well, for whatever
# the test process keeps of its own there, its defaults among them. That does not move
# the App Group, which is not under the home folder.
tests=0
SIMCTL_CHILD_CFFIXED_USER_HOME="$work/home" \
SIMCTL_CHILD_YAP_KEYBOARD_TESTS_STORES="$work/stores" \
SIMCTL_CHILD_YAP_KEYBOARD_TESTS_PICTURES="${YAP_KEYBOARD_TESTS_PICTURES:-}" \
  xcrun simctl spawn "$udid" "$platform/Developer/Library/Xcode/Agents/xctest" "$bundle" || tests=$?

after="$(app_group_settings)"
if [[ "$after" != "$before" ]]; then
  print -u2 "Yap's settings in the simulator's App Group changed while the tests ran. Before:"
  print -u2 -- "${before:-(no App Group for Yap)}"
  print -u2 "After:"
  print -u2 -- "${after:-(no App Group for Yap)}"
  exit 1
fi
print "Yap's settings in the simulator's App Group are as they were:"
print -- "${before:-(no App Group for Yap on this simulator)}"
exit $tests
