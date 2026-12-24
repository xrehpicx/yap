## What this changes

<!-- Describe the problem and what this PR changes, in plain language. -->

## Why it fits Yap

<!-- Yap is a life journal built to be simple, social, and private. How does this improve capture, privacy, speed, or native craft without adding bloat or cloud dependencies? -->

## Platform(s) touched

- [ ] macOS (`native/`, `bin/`, `scripts/`)
- [ ] iOS (`ios/YapCore/`, `ios/Yap/`, `ios/Shared/`)
- [ ] Docs / CI / Tooling

## How I tested it

<!-- List the exact commands and real-world / simulator checks you ran. -->

- [ ] Relevant unit tests pass (`swift test --package-path native` and/or `swift test --package-path ios/YapCore`)
- [ ] Exercised real usage on macOS or iOS Simulator (capture, keyboard, sync, or UI flow)
- [ ] Verified **Privacy Lock** (fail-closed) behavior if touching capture, keyboard, sync, media, or notifications
- [ ] Verified iOS extension isolation & `plutil -lint ios/Yap.xcodeproj/project.pbxproj` if touching `ios/`
- [ ] `git diff --check` is clean and no personal data, secrets, or release version bumps are included
