# Contributing to Yap

Thanks for helping build Yap. Bug reports, fixes, design craft, and well-scoped ideas are all welcome.

---

## Vision & What Belongs in Yap

**Yap is a life journal.** Its goal is to make documenting life as **simple**, **social**, and **private** as possible — across macOS and iOS, without forcing your voice, photos, spaces, or memories onto someone else's cloud.

Before opening an issue or pull request, check how your idea fits these principles:

### What we happily accept
- **Effortless, low-friction capture:** Faster dictation, quieter/smarter keyboard typing, instant camera & scan capture, meetings, ambient timelines, spatial memories, and ways to revisit your own life effortlessly.
- **Simple by default:** Features that work immediately with zero configuration, clean progressive disclosure, and plain concrete copy.
- **Local-first & private by architecture:** On-device Apple Silicon / Apple Intelligence processing, end-to-end encryption, Privacy Lock fail-closed safety, Ghost Mode, sender-owned media, and offline-first peer-to-peer sync/sharing.
- **Social without surveillance:** Sharing moments, meetings, chats, and AR spaces directly with people nearby or invited contacts — with clear attribution, sender control, and visible recording/privacy guarantees.
- **Speed, reliability & native craft:** Cutting latency, preventing audio/UI crashes, tightening extension memory usage, improving haptics/typography/accessibility (44pt touch targets, VoiceOver, Reduce Motion).

### What we will not accept
- **Cloud-mandatory features or accounts:** Nothing should require signing up for a Yap account, sending transcripts/media to a central Yap server, or adding third-party analytics/telemetry/tracking SDKs.
- **Covert or deceptive recording:** Never hide active recording indicators, silently bypass Ghost Mode or Privacy Lock, or relay private media through third parties without explicit sender permission.
- **Feature bloat or AI slop:** No cluttered dashboards, generic "AI assistant" chatbots disconnected from real capture workflows, or extra modal dialogs on the capture path.
- **Dictation or keyboard regressions:** Anything on the path from releasing the hotkey to inserting text — or typing in the iOS keyboard — must stay instant and lightweight.
- **License-incompatible dependencies:** Keep all dependencies compatible with **Apache-2.0** (no GPL/AGPL dependencies).

---

## Repo Map

| Path | What lives here |
|---|---|
| `native/` | macOS menu-bar & desktop Swift package (`yap-helper`, `YapObjCBridge`, `yap-helper-tests`) + macOS extensions (`native/Extensions/`, e.g. `YapQuickLook.appex`) |
| `bin/yap.js`, `scripts/` | Node.js CLI (`yap start`, `yap logs`, `yap doctor`, `yap transcribe`) and macOS app build/packaging scripts |
| `lib/server/`, `docker/yap-server/` | `yap server`: the Node.js compute server for Linux, and its Docker Compose templates. No dependencies, and no route that keeps anything |
| `ios/YapCore/` | Cross-target iOS Swift Package (`YapCore`, `YapTelemetry`, `YapVision`, `YapSemantics`, `YapTrace`, `YapSearch`) and fast host-runnable `YapCoreTests` |
| `ios/Yap/` | iOS app views, services, camera, sync, meetings, ambient, and keyboard integration |
| `ios/Shared/` | Code intentionally shared between the iOS app and extensions (e.g. `YapKeyboard`, `YapLiveActivity`, `YapShareExtension`) |
| `ios/YapSyncTests/` | Simulator-hosted integration tests for `YapSyncManager`, pairing, version gates, and `YapArtworkCache` |
| `docs/` | Architecture notes, benchmarks, and code-generated images |

---

## Local Setup

### macOS app & CLI
You need **macOS 14+** on Apple Silicon, **Node.js 20.11+**, and **Xcode / Command Line Tools** (note: `native/` targets Swift 5 language mode under Swift 6 toolchains, including Xcode 26.3 / Swift 6.2.4+).

```sh
git clone https://github.com/xrehpicx/yap.git
cd yap
node bin/yap.js start   # builds native/ into ~/Library/Application Support/yap/Yap.app
```

After editing anything in `native/`, restart to fingerprint & rebuild:

```sh
node bin/yap.js restart
# or rebuild explicitly:
npm run build:app
```

`node bin/yap.js run` runs in the foreground with logs in your terminal (note: macOS ties Microphone & Accessibility grants to your terminal while running this way).

### macOS Signing
macOS ties Microphone and Accessibility permissions to the app's code signature. The build picks the first **Developer ID Application** or **Apple Development** identity in your keychain so grants survive rebuilds (otherwise it ad-hoc signs). To pick an identity explicitly:

```sh
YAP_CODESIGN_IDENTITY="Apple Development: Your Name (TEAMID)" npm run build:app
```

> **Nested app extensions:** `Yap.app` bundles nested extensions such as `YapQuickLook.appex`. Always sign nested extensions inside-out before signing the enclosing `.app` bundle.

### iOS app
Open `ios/Yap.xcodeproj` in Xcode, or build from the command line for an iOS Simulator:

```sh
xcodebuild -project ios/Yap.xcodeproj -scheme Yap \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/yap-dd CODE_SIGNING_ALLOWED=NO build
```

---

## Fast Test Loops

Run targeted tests while iterating, and clean `.build` / `/tmp` DerivedData caches when finished to keep disk usage tidy.

### 1. macOS Swift tests
```sh
npm test
# Faster targeted filter:
swift test --package-path native --filter SomeTestClass
```

To test speech formatting on real audio without dictating:
```sh
say -o /tmp/test.wav --data-format=LEI16@16000 "First, refactor. Second, migrate."
node bin/yap.js transcribe /tmp/test.wav
```

`--raw` skips formatting; `--runs 5` repeats to benchmark latency.

The tests of `yap server` need only Node: `npm run test:server`. `YapServerInteropTests` (YapCore) and `ComputeServersTests` (native) run the real server against the Swift code.

### 2. iOS `YapCore` unit tests (runs natively in seconds — no simulator needed)
```sh
swift test --package-path ios/YapCore --filter SomeTestSuite
```

### 3. iOS Simulator integration tests (`YapSyncTests`)
```sh
xcodebuild -project ios/Yap.xcodeproj -scheme Yap \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath /tmp/yap-dd CODE_SIGNING_ALLOWED=NO build

ios/YapSyncTests/run-on-simulator.sh /tmp/yap-dd
rm -rf /tmp/yap-dd
```

### 4. Xcode project lint
Whenever you touch `ios/Yap.xcodeproj/project.pbxproj`, always verify it parses cleanly:
```sh
plutil -lint ios/Yap.xcodeproj/project.pbxproj
```

### 5. Measuring formatter changes on real recordings
`scripts/eval-wispr.py` scores Yap against recordings with reference transcripts and on-screen context (including a negative track verifying unrelated on-screen identifiers never alter output):

```sh
cd native && swift build -c release --arch arm64 && cd ..
scripts/eval-wispr.py --split dev --label my-change
scripts/eval-wispr.py --split dev --tracks A --reuse-audio my-change --show 10
```

Keep personal recordings and transcripts in `~/Library/Caches/yap` — **never commit real personal dictations, private names, tokens, or keys** into source or tests.

---

## Hard-Won Engineering Invariants

These are real pitfalls we have hit across iOS and macOS releases. Check every PR against them:

1. **Privacy Lock must ALWAYS fail closed.**
   - Never rely only on an in-memory SwiftUI flag for sensitive actions (camera start/shutter/recording, keyboard dictation/staging/clipboard callbacks, sync/artwork/widgets, or notifications).
   - Always re-read persisted settings (`loadPrivacyLockEnabled()`) right before starting capture or committing output. If settings cannot be read or decoded, treat the device as **locked**.
   - Under Privacy Lock, hide titles, thumbnails, and cached media, and purge in-flight captures/offers immediately.

2. **Respect iOS App Extension isolation & memory limits.**
   - Yap ships 4 iOS extensions: `YapKeyboard.appex`, `YapLiveActivity.appex`, `YapShareExtension.appex`, and `YapLockedCameraCapture.appex`.
   - `YapKeyboard.appex` runs under a strict ~50–60 MB Jetsam memory ceiling — **never invoke `FoundationModels` or load heavy ML models inside the keyboard extension**. Keep keyboard logic instant and lightweight.
   - `YapLockedCameraCapture.appex` intentionally has **no App Group entitlement**; never assume App Group access inside it.
   - Do not link app-only or forbidden frameworks into extensions, and verify target membership whenever adding files to `ios/Yap.xcodeproj/project.pbxproj`.

3. **Settings persistence can race across processes (`flock`).**
   - The iOS app, keyboard, share extension, and widgets share the App Group container (`group.com.yap-dictate.app`). Never assume a settings write succeeds synchronously without retry/error handling; respect existing save-retry and lock-file helpers.

4. **macOS audio safety & `YapObjCBridge`.**
   - `AVAudioEngine` / CoreAudio hardware reconfiguration on macOS can throw Objective-C `NSException`s that Swift `do/catch` cannot catch. Keep Obj-C exception boundaries in `YapObjCBridge` intact and never drop `YapObjCBridge` from `yap-helper` dependencies in `native/Package.swift`.

5. **End-to-end encrypted PhoneSync & version gates.**
   - Once a Mac is paired with E2EE (`e2eeRequired`), cleartext `401` responses must never unpair it; only refusals opened with the pairing's key count.
   - Version compatibility checks happen before syncing user payloads, and re-pairing or switching the primary Mac must invalidate in-flight uploads, watermarks, and version holds.

6. **Keep `native/` compatible with Xcode 26.3+ / Swift 6.2.4+.**
   - `native/Package.swift` uses `.swiftLanguageMode(.v5)` while compiling under Swift 6 toolchains. Avoid newer-SDK-only APIs without availability guards or compile-time checks.

7. **Design & copy craft.**
   - Visual language: paper, ink, and the orange caret (`#FF5A1F`).
   - Touch targets on iOS must be at least **44×44 pt** without overlapping at standard iPhone widths (375pt+).
   - Copy should be short, plain, and concrete — no marketing fluff or jargon.

---

## Code-Generated Images

Everything in `docs/images` is generated from code so it stays in sync with the app:

```sh
swift scripts/make-icon.swift                                 # native/Resources/AppIcon.icns
swift scripts/make-icon.swift --preview docs/images/icon.png  # the README icon
YAP_DOCS_DIR="$PWD/docs/images" swift test --package-path native --filter DocsImagesTests
```

---

## Pull Requests & Review Process

- **One focused change per PR.** Explain *what* changed, *why* it fits Yap, and *how* you verified it.
- **Verify real usage yourself.** Beyond unit tests, exercise the feature on a real Mac or iOS Simulator (and check Privacy Lock on/off transitions if relevant).
- **Do not bump versions or edit `CHANGELOG.md` / `YapChangelog.swift`** in normal feature PRs — release commits handle version bumps.
- **Check hygiene before opening:**
  - `git diff --check` is clean (no trailing whitespace or conflict markers)
  - `plutil -lint ios/Yap.xcodeproj/project.pbxproj` passes if edited
  - Relevant `native` and/or `ios/YapCore` + simulator tests pass
  - No secrets, `.p8` keys, tokens, or personal recordings in the diff
- By contributing, you agree your contribution is licensed under the **Apache License 2.0**.

---

## Releasing

See [RELEASING.md](RELEASING.md) for the end-to-end macOS packaging, Developer ID signing, Apple notarization, GitHub Release publishing, and iOS TestFlight workflow.
