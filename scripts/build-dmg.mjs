#!/usr/bin/env node
// Builds a signed macOS DMG (dist/Yap-<version>-arm64.dmg) containing Yap.app and an Applications symlink.
//
// Usage:
//   node scripts/build-dmg.mjs                # builds dist/Yap.app + dist/Yap-<version>-arm64.dmg
//   node scripts/build-dmg.mjs --skip-build   # packages existing dist/Yap.app into a DMG
//   YAP_REQUIRE_SIGNING=1 node scripts/build-dmg.mjs
//   YAP_NOTARIZE=1 APPLE_ID=... APPLE_APP_SPECIFIC_PASSWORD=... APPLE_TEAM_ID=... node scripts/build-dmg.mjs

import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'

const args = new Set(process.argv.slice(2))
const skipBuild = args.has('--skip-build')
const notarize = args.has('--notarize') || process.env.YAP_NOTARIZE === '1' || process.env.YAP_NOTARIZE === 'true'
const requireSigning = process.env.YAP_REQUIRE_SIGNING === '1' || process.env.YAP_REQUIRE_SIGNING === 'true'

const root = path.resolve(import.meta.dirname, '..')
const distDir = process.env.YAP_APP_DIR ?? path.join(root, 'dist')
const appPath = path.join(distDir, 'Yap.app')
const { version: pkgVersion } = JSON.parse(readFileSync(path.join(root, 'package.json'), 'utf8'))
const version = process.env.YAP_VERSION || pkgVersion
const dmgName = `Yap-${version}-arm64.dmg`
const dmgPath = path.join(distDir, dmgName)

function run(cmd, cmdArgs, options = {}) {
  const result = spawnSync(cmd, cmdArgs, { stdio: 'inherit', ...options })
  if (result.error) throw result.error
  if (result.status !== 0) process.exit(result.status ?? 1)
}

function signingIdentity() {
  if (process.env.YAP_CODESIGN_IDENTITY) return process.env.YAP_CODESIGN_IDENTITY
  const found = spawnSync('security', ['find-identity', '-v', '-p', 'codesigning'], { encoding: 'utf8' })
  const names = [...(found.stdout ?? '').matchAll(/"([^"]+)"/g)].map((match) => match[1])
  return (
    names.find((name) => name.startsWith('Developer ID Application')) ??
    names.find((name) => name.startsWith('Apple Development')) ??
    null
  )
}

if (!skipBuild) {
  run(process.execPath, [path.join(root, 'scripts', 'build-native.mjs')], {
    env: {
      ...process.env,
      YAP_APP_DIR: distDir,
      YAP_VERSION: version,
      YAP_REQUIRE_MODELS: process.env.YAP_REQUIRE_MODELS ?? (requireSigning || notarize ? '1' : '0'),
    },
  })
}

if (!existsSync(appPath)) {
  console.error(`yap: expected app bundle at ${appPath}`)
  process.exit(1)
}

function notarizeArtifact(artifactPath, label) {
  const profile = process.env.YAP_NOTARY_PROFILE || 'yap-notary'
  const appleId = process.env.APPLE_ID
  const password = process.env.APPLE_APP_SPECIFIC_PASSWORD
  const teamId = process.env.APPLE_TEAM_ID
  console.log(`Notarizing ${label} with Apple notarytool…`)
  if (appleId && password && teamId) {
    run('xcrun', [
      'notarytool',
      'submit',
      artifactPath,
      '--apple-id',
      appleId,
      '--password',
      password,
      '--team-id',
      teamId,
      '--wait',
    ])
  } else {
    run('xcrun', [
      'notarytool',
      'submit',
      artifactPath,
      '--keychain-profile',
      profile,
      '--wait',
    ])
  }
}

run('codesign', ['--verify', '--deep', '--strict', appPath])

// Notarize and staple Yap.app itself BEFORE packaging the DMG so the app bundle inside the
// DMG carries its own embedded notarization ticket (`Contents/CodeResources`). This allows
// Yap's in-app updater (`SecStaticCodeCheckValidityWithErrors` with `and notarized`) to verify
// staged updates cleanly on any Mac, even without an online ticket lookup.
if (notarize) {
  const appZip = path.join(tmpdir(), `yap-app-${process.pid}.zip`)
  rmSync(appZip, { force: true })
  try {
    run('ditto', ['-c', '-k', '--keepParent', appPath, appZip])
    notarizeArtifact(appZip, 'Yap.app')
    run('xcrun', ['stapler', 'staple', appPath])
    run('xcrun', ['stapler', 'validate', appPath])
  } finally {
    rmSync(appZip, { force: true })
  }
}

const staging = path.join(tmpdir(), `yap-dmg-${process.pid}`)
rmSync(staging, { recursive: true, force: true })
mkdirSync(staging, { recursive: true })
mkdirSync(distDir, { recursive: true })

try {
  // Preserve code signature extended attributes, stapled ticket, and symlinks via `ditto`.
  run('ditto', [appPath, path.join(staging, 'Yap.app')])
  symlinkSync('/Applications', path.join(staging, 'Applications'))

  rmSync(dmgPath, { force: true })
  run('hdiutil', [
    'create',
    '-volname',
    'Yap',
    '-srcfolder',
    staging,
    '-ov',
    '-format',
    'UDZO',
    '-imagekey',
    'zlib-level=9',
    dmgPath,
  ])
} finally {
  rmSync(staging, { recursive: true, force: true })
}

const identity = signingIdentity()
if (identity) {
  const signArgs = ['--force', '--sign', identity]
  if (identity.startsWith('Developer ID Application')) signArgs.push('--timestamp')
  signArgs.push(dmgPath)
  run('codesign', signArgs)
  run('codesign', ['--verify', '--verbose=2', dmgPath])
} else if (requireSigning) {
  console.error('yap: YAP_REQUIRE_SIGNING is set, but no Apple signing identity was found for the DMG.')
  process.exit(1)
} else {
  console.warn('yap: no signing identity found; DMG was created unsigned.')
}

if (notarize) {
  notarizeArtifact(dmgPath, dmgName)
  run('xcrun', ['stapler', 'staple', dmgPath])
  run('xcrun', ['stapler', 'validate', dmgPath])
}

const sha256 = createHash('sha256').update(readFileSync(dmgPath)).digest('hex')
const sumsPath = path.join(distDir, 'SHA256SUMS.txt')
writeFileSync(sumsPath, `${sha256}  ${dmgName}\n`)

console.log(`Built ${dmgPath} (sha256: ${sha256})`)
if (identity) {
  const info = spawnSync('codesign', ['-dv', dmgPath], { encoding: 'utf8' })
  const details = (info.stderr ?? '').trim()
  if (details) console.log(details)
}
