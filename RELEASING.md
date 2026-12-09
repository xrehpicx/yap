# Releasing Yap

This guide covers the complete end-to-end release workflow for Yap on Apple Silicon macOS: pre-release verification, packaging `Yap.app` and `Yap-<version>-arm64.dmg`, Developer ID signing, Apple notarization and stapling, publishing the GitHub Release, and reinstalling `/Applications/Yap.app` locally.

Yap is distributed via signed and Apple-notarized GitHub Release DMGs (and direct source installs via `npm install -g github:xrehpicx/yap`). It is not published to the public npm registry.

---

## 1. Prerequisites & One-Time Mac Setup

### Required tools
- macOS 14+ on Apple Silicon (`arm64`)
- Node.js 20.11+
- Xcode Command Line Tools (`swift`, `codesign`, `hdiutil`, `ditto`, `xcrun notarytool`, `xcrun stapler`, `spctl`)
- GitHub CLI (`gh`) authenticated to `xrehpicx/yap` (`gh auth status`)

### Developer ID Application certificate
Install your **Developer ID Application** certificate and private key in your macOS login Keychain and verify it is visible to `codesign`:

```sh
security find-identity -v -p codesigning
```

You should see an entry matching `Developer ID Application: <Name> (<TEAM_ID>)`.
- `scripts/build-native.mjs` and `scripts/build-dmg.mjs` automatically pick the first `Developer ID Application` identity (override with `YAP_CODESIGN_IDENTITY="..."`).
- Using a real Developer ID certificate with Hardened Runtime (`--options runtime --timestamp`) is required for Apple notarization, Gatekeeper acceptance, preserving Microphone/Accessibility permissions across updates, and Yap's built-in auto-updater Team ID check.

### Bundled Core ML models
Production builds (`YAP_REQUIRE_SIGNING=1` or `--notarize`) set `YAP_REQUIRE_MODELS=1` by default and embed two local Core ML models inside `Yap.app/Contents/Resources/` so fresh DMG installs work out of the box:

- `~/Library/Application Support/FluidAudio/Models/yap-formatter-65m-coreml/` (`YapFormatter.mlmodelc`, `vocab.txt`)
- `~/Library/Application Support/FluidAudio/Models/yap-repair-22m-coreml/` (`YapRepair.mlmodelc`, `vocab.txt`)

Confirm both directories exist before packaging; otherwise `build-native.mjs` will exit with an error.

### Bundled MLX language model helper (`yap-mlx`)
`build-native.mjs` also builds the standalone `native/mlx-llm` package with `xcodebuild` and ships it as `Yap.app/Contents/MacOS/yap-mlx`, with its Metal library in `Contents/Resources/mlx-swift_Cmlx.bundle` (MLX finds it through the app bundle; a bare `mlx.metallib` inside `Contents/MacOS` fails `codesign --verify --strict`). `yap-mlx` is signed first, with Hardened Runtime and a timestamp, before the app.

- The build is cached in `~/Library/Caches/yap/mlx-build/`, keyed by a SHA-256 of `native/mlx-llm/Package.swift`, `Package.resolved`, and `Sources/**`, so it only rebuilds when `native/mlx-llm` changes (the first build takes a few minutes).
- It needs Xcode's Metal Toolchain once per machine: `xcodebuild -downloadComponent MetalToolchain`.
- `YAP_REQUIRE_MODELS=1` (production) also requires `yap-mlx`; set `YAP_REQUIRE_MLX=0` to override. Dev builds warn and fall back to `llama-server` if it fails, and `YAP_SKIP_MLX=1` skips it entirely.

### One-time Apple notarization Keychain profile (`yap-notary`)
`scripts/build-dmg.mjs --notarize` defaults to the `yap-notary` Keychain profile (override with `YAP_NOTARY_PROFILE`). Create it once per release machine using **either** an App-Specific Password or an App Store Connect API Key:

**Option A — App-Specific Password** (from [account.apple.com](https://account.apple.com) → Sign-In & Security → App-Specific Passwords):

```sh
xcrun notarytool store-credentials yap-notary \
  --apple-id "<your-apple-id>" \
  --team-id "<YOUR_TEAM_ID>" \
  --password "<xxxx-xxxx-xxxx-xxxx>"
```

**Option B — App Store Connect API Key** (from App Store Connect → Users and Access → Integrations → App Store Connect API → Team Keys, Developer role):

```sh
chmod 600 ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8
xcrun notarytool store-credentials yap-notary \
  --key ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8 \
  --key-id "<KEY_ID>" \
  --issuer "<ISSUER_ID>"
```

Verify the saved profile works:

```sh
xcrun notarytool history --keychain-profile yap-notary
```

> **Security:** Never commit `.p12` certificates, `.p8` keys, or app-specific passwords to git, and never echo them into logs or terminals.

---

## 2. Pre-Release Verification & Version Bump

1. Ensure `main` is up to date and clean (`git status --short`).
2. Bump the version in:
   - `package.json` (`"version": "X.Y.Z"`)
   - `CHANGELOG.md` (add a `## X.Y.Z` section at the top)
   - `README.md` (update the latest DMG filename `Yap-X.Y.Z-arm64.dmg`)
3. Run the full test and syntax checks:

```sh
swift test --package-path native
node --check bin/yap.js scripts/build-native.mjs scripts/build-dmg.mjs
```

4. Commit and push `main`:

```sh
git add package.json CHANGELOG.md README.md
git commit -m "chore: release vX.Y.Z"
git push origin main
```

5. Create and push the annotated release tag:

```sh
git tag -a vX.Y.Z -m "Yap vX.Y.Z"
git push origin vX.Y.Z
```

---

## 3. Build, Sign, Notarize, and Staple the DMG

### Automated CI path
Pushing a `v*` tag triggers [`.github/workflows/release.yml`](.github/workflows/release.yml), which builds, signs, notarizes, and publishes the GitHub Release when GitHub Actions and repository secrets (`MACOS_CERT_P12_BASE64`, `MACOS_CERT_PASSWORD`, `APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD`, `APPLE_TEAM_ID`) are active.

### Local release path (direct or fallback when CI is unavailable)
Run a single command from the repo root:

```sh
YAP_REQUIRE_SIGNING=1 node scripts/build-dmg.mjs --notarize
```

What this executes automatically:
1. Calls `scripts/build-native.mjs` with `YAP_REQUIRE_MODELS=1` to compile `yap-helper` (`swift build -c release --arch arm64`), strip debug symbols, bundle `AppIcon.icns` + both Core ML models, write `Info.plist`, sign `dist/Yap.app` with Hardened Runtime + timestamp + `native/Resources/Yap.entitlements`, and verify with `codesign --verify --deep --strict`.
2. Stages `dist/Yap.app` via `ditto` (preserving extended attributes and signatures) alongside an `/Applications` symlink and creates a compressed UDZO image at `dist/Yap-X.Y.Z-arm64.dmg`.
3. Signs `dist/Yap-X.Y.Z-arm64.dmg` with Developer ID + `--timestamp` and verifies the signature.
4. Submits the DMG to Apple's notary service via `xcrun notarytool submit ... --keychain-profile yap-notary --wait`.
5. Staples and validates the notarization ticket with `xcrun stapler staple` and `xcrun stapler validate`.
6. Computes `dist/SHA256SUMS.txt` **after stapling** (critical: stapling modifies the DMG bytes, and Yap's auto-updater validates downloads strictly against `SHA256SUMS.txt`).

> If you ever notarize and staple a DMG manually outside `build-dmg.mjs`, always recompute the checksum **after** stapling:
> ```sh
> cd dist && shasum -a 256 Yap-X.Y.Z-arm64.dmg > SHA256SUMS.txt
> ```

### Verify signatures, staple, and Gatekeeper

```sh
VERSION="$(node -p "require('./package.json').version")"
codesign --verify --deep --strict --verbose=2 dist/Yap.app
codesign --verify --verbose=2 "dist/Yap-${VERSION}-arm64.dmg"
xcrun stapler validate "dist/Yap-${VERSION}-arm64.dmg"
spctl -a -t open --context context:primary-signature -v "dist/Yap-${VERSION}-arm64.dmg"
cat dist/SHA256SUMS.txt
```

Confirm `spctl` outputs:

```text
dist/Yap-X.Y.Z-arm64.dmg: accepted
source=Notarized Developer ID
```

---

## 4. Publish the GitHub Release

Upload **both** `dist/Yap-X.Y.Z-arm64.dmg` and `dist/SHA256SUMS.txt` (Yap's built-in auto-updater expects both exact asset names on the latest GitHub Release):

```sh
VERSION="$(node -p "require('./package.json').version")"
TAG="v${VERSION}"

gh release create "$TAG" \
  "dist/Yap-${VERSION}-arm64.dmg" \
  dist/SHA256SUMS.txt \
  --title "Yap ${TAG}" \
  --latest \
  --notes-file - <<'EOF'
## Highlights
- Copy the concise bullets for this release from CHANGELOG.md.

Developer ID signed and Apple notarized.
EOF
```

Verify the published release and uploaded assets:

```sh
gh release view "$TAG" --json url,tagName,name,isDraft,isPrerelease,publishedAt,assets \
  --jq '{url, tagName, name, isDraft, isPrerelease, publishedAt, assets: [.assets[] | {name, size}]}'
```

*(If a release already exists and you need to replace assets, use `gh release upload "$TAG" "dist/Yap-${VERSION}-arm64.dmg" dist/SHA256SUMS.txt --clobber`.)*

---

## 5. Reinstall & Restart `/Applications/Yap.app` Locally

After publishing, install the freshly signed build into `/Applications/Yap.app` and restart the live menu bar app:

```sh
yap stop || pkill -x Yap || true
YAP_REQUIRE_SIGNING=1 YAP_REQUIRE_MODELS=1 node scripts/build-native.mjs --install
open -a /Applications/Yap.app
```

`scripts/build-native.mjs --install` reuses Swift's incremental build cache (`~/Library/Caches/yap/build`), swaps `/Applications/Yap.app` atomically, and updates `~/Library/Application Support/yap/build.json` so the `yap` CLI recognizes the installed build.

Verify the running local install:

```sh
defaults read /Applications/Yap.app/Contents/Info.plist CFBundleShortVersionString
codesign --verify --deep --strict /Applications/Yap.app
yap status
yap doctor
```

---

## 6. Troubleshooting

- **Notarization returned `Invalid`:** Inspect Apple's detailed JSON log using the Submission ID printed by `notarytool`:
  ```sh
  xcrun notarytool log <SUBMISSION_ID> --keychain-profile yap-notary
  ```
- **Missing `yap-notary` Keychain profile:** Re-run `xcrun notarytool store-credentials yap-notary ...` from Section 1.
- **`YAP_REQUIRE_MODELS` error:** Confirm both `yap-formatter-65m-coreml` and `yap-repair-22m-coreml` exist under `~/Library/Application Support/FluidAudio/Models/`.
- **Auto-updater rejects DMG checksum:** Confirm `dist/SHA256SUMS.txt` was generated **after** `xcrun stapler staple`, and re-upload `SHA256SUMS.txt` with `gh release upload <tag> dist/SHA256SUMS.txt --clobber`.
- **Gatekeeper says `rejected`:** Confirm the DMG was signed with a `Developer ID Application` certificate (not `Apple Development` or ad-hoc) and stapled cleanly (`xcrun stapler validate`).
