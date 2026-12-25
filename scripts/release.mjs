#!/usr/bin/env node
// Fast parallel release runner for Yap (macOS signed/notarized DMG + GitHub Release,
// and iOS App Store Connect / TestFlight archive & upload).
//
// Keeps persistent incremental caches in ~/Library/Caches/yap/ (macOS SwiftPM, MLX helper,
// and iOS Release DerivedData) and overlaps macOS + iOS builds, notarization, and uploads
// so warm releases complete in ~2-3 minutes instead of 20-30 minutes.
//
// Usage:
//   node scripts/release.mjs                      # macOS + iOS in parallel
//   node scripts/release.mjs --macos-only         # macOS DMG + GitHub Release only
//   node scripts/release.mjs --ios-only           # iOS TestFlight archive + upload + public beta only
//   node scripts/release.mjs --skip-github        # build/notarize without gh release upload
//   node scripts/release.mjs --skip-public-tf     # upload to TestFlight without external/public beta submission
//   node scripts/release.mjs --clean-ios          # wipe persistent iOS Release DerivedData first
//   node scripts/release.mjs --dry-run            # print planned steps & paths without building
//
// Environment variables (never printed):
//   YAP_NOTARY_PROFILE   Keychain profile for notarytool (default: yap-notary)
//   YAP_ASC_KEY_PATH     Path to AuthKey_<ID>.p8 (auto-discovered in ~/.appstoreconnect/private_keys)
//   YAP_ASC_KEY_ID       App Store Connect API Key ID (auto-parsed from AuthKey_<ID>.p8 filename)
//   YAP_ASC_ISSUER_ID    App Store Connect Issuer ID (or stored in ~/.appstoreconnect/issuer_id)
//   YAP_TEAM_ID          Apple Developer Team ID (default: R9QFK9NM3Y)

import { spawn } from 'node:child_process'
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import path from 'node:path'
import { publishToPublicTestFlight } from './testflight-public.mjs'

const args = new Set(process.argv.slice(2))
const macosOnly = args.has('--macos-only')
const iosOnly = args.has('--ios-only')
const skipGithub = args.has('--skip-github')
const skipPublicTestFlight = args.has('--skip-public-tf')
const cleanIos = args.has('--clean-ios')
const dryRun = args.has('--dry-run')

if (args.has('--help') || args.has('-h')) {
  console.log(
    'usage: node scripts/release.mjs [--macos-only] [--ios-only] [--skip-github] [--skip-public-tf] [--clean-ios] [--dry-run]',
  )
  process.exit(0)
}

const root = path.resolve(import.meta.dirname, '..')
const { version } = JSON.parse(readFileSync(path.join(root, 'package.json'), 'utf8'))
const tag = `v${version}`
const teamId = process.env.YAP_TEAM_ID || 'R9QFK9NM3Y'
const cacheRoot = path.join(homedir(), 'Library', 'Caches', 'yap')
const iosDerivedData = path.join(cacheRoot, 'ios-release-dd')
const distDir = process.env.YAP_APP_DIR ?? path.join(root, 'dist')
const dmgName = `Yap-${version}-arm64.dmg`
const dmgPath = path.join(distDir, dmgName)
const sumsPath = path.join(distDir, 'SHA256SUMS.txt')

function formatDuration(ms) {
  const s = Math.round(ms / 1000)
  return s >= 60 ? `${Math.floor(s / 60)}m${String(s % 60).padStart(2, '0')}s` : `${s}s`
}

function runAsync(label, cmd, cmdArgs, options = {}) {
  const started = Date.now()
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, cmdArgs, {
      cwd: options.cwd ?? root,
      env: options.env ?? process.env,
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    const prefix = (chunk, stream) => {
      const text = chunk.toString()
      for (const line of text.split(/\r?\n/)) {
        if (line.length > 0) stream.write(`[${label}] ${line}\n`)
      }
    }
    child.stdout.on('data', (c) => prefix(c, process.stdout))
    child.stderr.on('data', (c) => prefix(c, process.stderr))
    child.on('error', reject)
    child.on('close', (code) => {
      const elapsed = formatDuration(Date.now() - started)
      if (code === 0) {
        console.log(`[${label}] done (${elapsed})`)
        resolve(Date.now() - started)
      } else {
        reject(new Error(`[${label}] exited with code ${code} after ${elapsed}`))
      }
    })
  })
}

function resolveAscCredentials() {
  const ascDir = path.join(homedir(), '.appstoreconnect')
  const keyDir = path.join(ascDir, 'private_keys')
  let keyPath = process.env.YAP_ASC_KEY_PATH || ''
  if (!keyPath && existsSync(keyDir)) {
    const p8 = readdirSync(keyDir)
      .filter((f) => f.startsWith('AuthKey_') && f.endsWith('.p8'))
      .sort()[0]
    if (p8) keyPath = path.join(keyDir, p8)
  }
  let keyId = process.env.YAP_ASC_KEY_ID || ''
  if (!keyId && keyPath) {
    const match = path.basename(keyPath).match(/^AuthKey_([A-Za-z0-9]+)\.p8$/)
    if (match) keyId = match[1]
  }
  let issuerId = process.env.YAP_ASC_ISSUER_ID || ''
  if (!issuerId) {
    for (const candidate of [
      path.join(ascDir, 'issuer_id'),
      path.join(ascDir, '.issuer'),
      '/tmp/yap-b14-release/.issuer',
    ]) {
      if (existsSync(candidate)) {
        issuerId = readFileSync(candidate, 'utf8').trim()
        if (issuerId) break
      }
    }
  }
  if (!keyPath || !existsSync(keyPath) || !keyId || !issuerId) {
    throw new Error(
      'Missing App Store Connect credentials. Place AuthKey_<ID>.p8 in ~/.appstoreconnect/private_keys/ and Issuer ID in ~/.appstoreconnect/issuer_id (or set YAP_ASC_KEY_PATH, YAP_ASC_KEY_ID, YAP_ASC_ISSUER_ID).',
    )
  }
  return { keyPath, keyId, issuerId }
}

function changelogSection(ver) {
  const text = readFileSync(path.join(root, 'CHANGELOG.md'), 'utf8')
  const header = `## ${ver}`
  const start = text.indexOf(header)
  if (start === -1) return `Release ${tag}`
  const rest = text.slice(start)
  const next = rest.indexOf('\n## ', header.length)
  return (next === -1 ? rest : rest.slice(0, next)).trim()
}

async function runMacOS() {
  const macEnv = {
    ...process.env,
    YAP_VERSION: version,
    YAP_REQUIRE_SIGNING: '1',
    YAP_REQUIRE_MODELS: '1',
    YAP_NOTARIZE: '1',
    YAP_DMG_FORMAT: process.env.YAP_DMG_FORMAT || 'ULFO',
  }
  await runAsync('macOS:build', process.execPath, [path.join(root, 'scripts', 'build-native.mjs')], { env: macEnv })
  await runAsync(
    'macOS:dmg+notarize',
    process.execPath,
    [path.join(root, 'scripts', 'build-dmg.mjs'), '--skip-build', '--notarize'],
    { env: macEnv },
  )
  if (!skipGithub) {
    const notesPath = path.join(tmpdir(), `yap-release-notes-${version}-${process.pid}.md`)
    writeFileSync(notesPath, changelogSection(version) + '\n')
    try {
      const exists = await new Promise((resolve) => {
        const p = spawn('gh', ['release', 'view', tag], { cwd: root, stdio: 'ignore' })
        p.on('close', (code) => resolve(code === 0))
      })
      if (exists) {
        await runAsync('macOS:gh-upload', 'gh', ['release', 'upload', tag, dmgPath, sumsPath, '--clobber'])
      } else {
        await runAsync('macOS:gh-release', 'gh', [
          'release',
          'create',
          tag,
          dmgPath,
          sumsPath,
          '--title',
          `Yap ${tag}`,
          '--notes-file',
          notesPath,
        ])
      }
    } finally {
      rmSync(notesPath, { force: true })
    }
  }
}

async function runIOS() {
  const { keyPath, keyId, issuerId } = resolveAscCredentials()
  if (cleanIos) rmSync(iosDerivedData, { recursive: true, force: true })
  mkdirSync(iosDerivedData, { recursive: true })

  const work = path.join(tmpdir(), `yap-ios-release-${version}-${process.pid}`)
  const archivePath = path.join(work, 'Yap.xcarchive')
  const exportDir = path.join(work, 'export')
  const exportPlist = path.join(work, 'ExportOptions.plist')
  mkdirSync(work, { recursive: true })

  writeFileSync(
    exportPlist,
    `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>destination</key>
  <string>upload</string>
  <key>method</key>
  <string>app-store-connect</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${teamId}</string>
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
`,
  )

  const authArgs = [
    '-allowProvisioningUpdates',
    '-authenticationKeyPath',
    keyPath,
    '-authenticationKeyID',
    keyId,
    '-authenticationKeyIssuerID',
    issuerId,
  ]

  try {
    await runAsync(
      'iOS:archive',
      'xcodebuild',
      [
        '-project',
        'ios/Yap.xcodeproj',
        '-scheme',
        'Yap',
        '-configuration',
        'Release',
        '-destination',
        'generic/platform=iOS',
        '-archivePath',
        archivePath,
        '-derivedDataPath',
        iosDerivedData,
        '-quiet',
        'SWIFT_COMPILATION_MODE=singlefile',
        'COMPILER_INDEX_STORE_ENABLE=NO',
        ...authArgs,
        'archive',
      ],
      { env: { ...process.env, YAP_REQUIRE_MODELS: '1' } },
    )

    await runAsync('iOS:upload', 'xcodebuild', [
      '-exportArchive',
      '-archivePath',
      archivePath,
      '-exportOptionsPlist',
      exportPlist,
      '-exportPath',
      exportDir,
      '-quiet',
      ...authArgs,
    ])
  } finally {
    rmSync(work, { recursive: true, force: true })
  }

  if (!skipPublicTestFlight) {
    const tfStarted = Date.now()
    await publishToPublicTestFlight()
    console.log(`[iOS:public-testflight] done (${formatDuration(Date.now() - tfStarted)})`)
  }
}

const startedAll = Date.now()
if (dryRun) {
  console.log(
    JSON.stringify(
      {
        version,
        tag,
        macos: !iosOnly,
        ios: !macosOnly,
        publicTestFlight: !macosOnly && !skipPublicTestFlight,
        skipGithub,
        iosDerivedData,
        dmgPath,
        dmgFormat: process.env.YAP_DMG_FORMAT || 'ULFO',
      },
      null,
      2,
    ),
  )
  process.exit(0)
}

const jobs = []
if (!iosOnly) jobs.push(runMacOS())
if (!macosOnly) jobs.push(runIOS())

await Promise.all(jobs)
console.log(`Release ${tag} finished in ${formatDuration(Date.now() - startedAll)}`)
