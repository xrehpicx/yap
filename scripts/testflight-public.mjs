#!/usr/bin/env node
// Distributes an uploaded iOS build to external / public TestFlight beta groups
// via the App Store Connect API using the same .p8 key + issuer ID as release.mjs.
//
// Usage:
//   node scripts/testflight-public.mjs                      # wait for current pbxproj build & publish to public TestFlight
//   node scripts/testflight-public.mjs --build 29           # target specific build number
//   node scripts/testflight-public.mjs --status-only        # inspect external groups & latest build states without mutating
//   node scripts/testflight-public.mjs --no-wait            # fail immediately if build is still PROCESSING
//
// Never prints keys, issuer IDs, or JWT tokens.

import { createPrivateKey, sign } from 'node:crypto'
import { existsSync, readdirSync, readFileSync } from 'node:fs'
import { homedir } from 'node:os'
import path from 'node:path'

const ASC_BASE = 'https://api.appstoreconnect.apple.com'
const BUNDLE_ID = process.env.YAP_IOS_BUNDLE_ID || 'com.yap-dictate.ios'
const root = path.resolve(import.meta.dirname, '..')

function parseArgs(argv) {
  const opts = {
    build: null,
    marketingVersion: null,
    statusOnly: false,
    wait: true,
    timeoutMs: 20 * 60 * 1000,
    pollMs: 15 * 1000,
    groupName: null,
  }
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]
    if (a === '--build' && argv[i + 1]) opts.build = argv[++i]
    else if (a === '--version' && argv[i + 1]) opts.marketingVersion = argv[++i]
    else if (a === '--group' && argv[i + 1]) opts.groupName = argv[++i]
    else if (a === '--status-only') opts.statusOnly = true
    else if (a === '--no-wait') opts.wait = false
    else if (a === '--timeout-minutes' && argv[i + 1]) opts.timeoutMs = Number(argv[++i]) * 60 * 1000
  }
  return opts
}

export function resolveAscCredentials() {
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
      'Missing App Store Connect credentials. Place AuthKey_<ID>.p8 in ~/.appstoreconnect/private_keys/ and Issuer ID in ~/.appstoreconnect/issuer_id.',
    )
  }
  return { keyPath, keyId, issuerId }
}

export function readIosBuildInfo() {
  const pbx = readFileSync(path.join(root, 'ios', 'Yap.xcodeproj', 'project.pbxproj'), 'utf8')
  const verMatch = pbx.match(/MARKETING_VERSION\s*=\s*([^;\s]+);/)
  const buildMatch = pbx.match(/CURRENT_PROJECT_VERSION\s*=\s*([^;\s]+);/)
  return {
    marketingVersion: verMatch?.[1] ?? null,
    buildNumber: buildMatch?.[1] ?? null,
  }
}

function readWhatsNew() {
  const pkg = JSON.parse(readFileSync(path.join(root, 'package.json'), 'utf8'))
  const changelog = readFileSync(path.join(root, 'CHANGELOG.md'), 'utf8')
  const header = `## ${pkg.version}`
  const start = changelog.indexOf(header)
  if (start === -1) return `Yap iOS update (${pkg.version})`
  const rest = changelog.slice(start)
  const next = rest.indexOf('\n## ', header.length)
  const section = (next === -1 ? rest : rest.slice(0, next))
    .replace(/^##[^\n]*\n+/, '')
    .trim()
  // TestFlight whatsNew max length is 4000 characters.
  return section.slice(0, 3900)
}

function base64url(input) {
  return Buffer.from(input)
    .toString('base64')
    .replace(/=/g, '')
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
}

function createAscClient(creds) {
  const privateKey = createPrivateKey(readFileSync(creds.keyPath, 'utf8'))
  let cachedToken = null
  let cachedExp = 0

  function getToken() {
    const now = Math.floor(Date.now() / 1000)
    if (cachedToken && now < cachedExp - 120) return cachedToken
    const exp = now + 15 * 60
    const header = base64url(JSON.stringify({ alg: 'ES256', kid: creds.keyId, typ: 'JWT' }))
    const payload = base64url(JSON.stringify({ iss: creds.issuerId, iat: now, exp, aud: 'appstoreconnect-v1' }))
    const signingInput = `${header}.${payload}`
    const sig = sign('sha256', Buffer.from(signingInput), { key: privateKey, dsaEncoding: 'ieee-p1363' })
    cachedToken = `${signingInput}.${base64url(sig)}`
    cachedExp = exp
    return cachedToken
  }

  async function request(method, pathname, body = undefined) {
    const url = pathname.startsWith('http') ? pathname : `${ASC_BASE}${pathname}`
    const res = await fetch(url, {
      method,
      headers: {
        Authorization: `Bearer ${getToken()}`,
        'Content-Type': 'application/json',
        Accept: 'application/json',
      },
      body: body !== undefined ? JSON.stringify(body) : undefined,
    })
    const text = await res.text()
    let json = null
    if (text) {
      try {
        json = JSON.parse(text)
      } catch {
        json = { raw: text }
      }
    }
    if (!res.ok) {
      const detail = json?.errors?.map((e) => `${e.code || e.status}: ${e.title || ''} ${e.detail || ''}`.trim()).join('; ')
      const err = new Error(`ASC ${method} ${pathname} -> HTTP ${res.status}${detail ? ` (${detail})` : ''}`)
      err.status = res.status
      err.body = json
      throw err
    }
    return json
  }

  return { request }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

async function findApp(asc) {
  const res = await asc.request('GET', `/v1/apps?filter[bundleId]=${encodeURIComponent(BUNDLE_ID)}&limit=5`)
  const app = res?.data?.find((a) => a.attributes?.bundleId === BUNDLE_ID) ?? res?.data?.[0]
  if (!app) throw new Error(`App Store Connect app not found for bundleId ${BUNDLE_ID}`)
  return app
}

async function fetchExternalGroups(asc, appId) {
  // `/v1/apps/{id}/betaGroups` rejects `filter[isInternalGroup]` (HTTP 400); filter client-side.
  const res = await asc.request('GET', `/v1/apps/${appId}/betaGroups?limit=50`)
  return (res?.data ?? []).filter((g) => g.attributes?.isInternalGroup === false)
}

async function fetchBuild(asc, appId, marketingVersion, buildNumber) {
  const params = new URLSearchParams({
    'filter[app]': appId,
    'filter[version]': String(buildNumber),
    include: 'buildBetaDetail,preReleaseVersion',
    limit: '10',
  })
  if (marketingVersion) params.set('filter[preReleaseVersion.version]', String(marketingVersion))
  const res = await asc.request('GET', `/v1/builds?${params.toString()}`)
  const builds = res?.data ?? []
  const included = res?.included ?? []
  if (builds.length === 0) return null
  const build = builds[0]
  const betaDetailId = build.relationships?.buildBetaDetail?.data?.id
  const betaDetail = included.find((x) => x.type === 'buildBetaDetails' && x.id === betaDetailId) ?? null
  const preRelId = build.relationships?.preReleaseVersion?.data?.id
  const preRel = included.find((x) => x.type === 'preReleaseVersions' && x.id === preRelId) ?? null
  return { build, betaDetail, preRel }
}

async function waitForValidBuild(asc, appId, marketingVersion, buildNumber, { wait, timeoutMs, pollMs }) {
  const deadline = Date.now() + timeoutMs
  let lastState = null
  while (true) {
    const found = await fetchBuild(asc, appId, marketingVersion, buildNumber)
    if (found) {
      const state = found.build.attributes?.processingState
      if (state !== lastState) {
        console.log(
          `[TestFlight] Build ${marketingVersion ?? '?'} (${buildNumber}) state: ${state}` +
            (found.betaDetail?.attributes?.externalBuildState
              ? ` · external: ${found.betaDetail.attributes.externalBuildState}`
              : ''),
        )
        lastState = state
      }
      if (state === 'VALID') return found
      if (state === 'INVALID' || state === 'FAILED') {
        throw new Error(`Build ${marketingVersion} (${buildNumber}) failed processing with state ${state}`)
      }
    } else if (lastState !== 'MISSING') {
      console.log(`[TestFlight] Waiting for build ${marketingVersion ?? '?'} (${buildNumber}) to appear in App Store Connect...`)
      lastState = 'MISSING'
    }
    if (!wait || Date.now() >= deadline) {
      throw new Error(`Timed out waiting for build ${marketingVersion} (${buildNumber}) to finish processing (last state: ${lastState})`)
    }
    await sleep(pollMs)
  }
}

async function clearSupersededPendingReviews(asc, appId, marketingVersion, currentBuildId, groups) {
  const params = new URLSearchParams({
    'filter[app]': appId,
    'filter[expired]': 'false',
    include: 'buildBetaDetail',
    limit: '50',
  })
  if (marketingVersion) params.set('filter[preReleaseVersion.version]', String(marketingVersion))
  const res = await asc.request('GET', `/v1/builds?${params.toString()}`)
  const included = res?.included ?? []
  const blockingStates = new Set(['WAITING_FOR_BETA_REVIEW', 'IN_BETA_REVIEW'])
  let cleared = 0
  for (const b of res?.data ?? []) {
    if (b.id === currentBuildId) continue
    const detailId = b.relationships?.buildBetaDetail?.data?.id
    const detail = included.find((x) => x.type === 'buildBetaDetails' && x.id === detailId)
    const ext = detail?.attributes?.externalBuildState
    if (!blockingStates.has(ext)) continue
    for (const group of groups) {
      try {
        await asc.request('DELETE', `/v1/betaGroups/${group.id}/relationships/builds`, {
          data: [{ type: 'builds', id: b.id }],
        })
      } catch {
        // Group may not contain this older build.
      }
    }
    await asc.request('PATCH', `/v1/builds/${b.id}`, {
      data: { type: 'builds', id: b.id, attributes: { expired: true } },
    })
    console.log(`[TestFlight] Expired superseded pending-review build ${marketingVersion ?? '?'} (${b.attributes?.version})`)
    cleared++
  }
  return cleared
}

async function submitBetaAppReview(asc, buildId) {
  await asc.request('POST', '/v1/betaAppReviewSubmissions', {
    data: {
      type: 'betaAppReviewSubmissions',
      relationships: {
        build: { data: { type: 'builds', id: buildId } },
      },
    },
  })
}

async function ensureWhatsNew(asc, buildId, whatsNew) {
  if (!whatsNew) return
  const existing = await asc.request('GET', `/v1/builds/${buildId}/betaBuildLocalizations?limit=20`)
  const enUS = existing?.data?.find((l) => l.attributes?.locale === 'en-US') ?? existing?.data?.[0]
  if (enUS) {
    if (enUS.attributes?.whatsNew === whatsNew) return
    await asc.request('PATCH', `/v1/betaBuildLocalizations/${enUS.id}`, {
      data: {
        type: 'betaBuildLocalizations',
        id: enUS.id,
        attributes: { whatsNew },
      },
    })
  } else {
    await asc.request('POST', '/v1/betaBuildLocalizations', {
      data: {
        type: 'betaBuildLocalizations',
        attributes: { locale: 'en-US', whatsNew },
        relationships: {
          build: { data: { type: 'builds', id: buildId } },
        },
      },
    })
  }
}

export async function publishToPublicTestFlight(rawOpts = {}) {
  const defaults = readIosBuildInfo()
  const opts = {
    build: rawOpts.build ?? defaults.buildNumber,
    marketingVersion: rawOpts.marketingVersion ?? defaults.marketingVersion,
    statusOnly: rawOpts.statusOnly ?? false,
    wait: rawOpts.wait ?? true,
    timeoutMs: rawOpts.timeoutMs ?? 20 * 60 * 1000,
    pollMs: rawOpts.pollMs ?? 15 * 1000,
    groupName: rawOpts.groupName ?? null,
  }

  const creds = resolveAscCredentials()
  const asc = createAscClient(creds)
  const app = await findApp(asc)
  const groups = await fetchExternalGroups(asc, app.id)

  console.log(`[TestFlight] App: ${app.attributes?.name} (${BUNDLE_ID})`)
  if (groups.length === 0) {
    console.log('[TestFlight] No external beta groups found.')
  } else {
    for (const g of groups) {
      const attrs = g.attributes || {}
      console.log(
        `[TestFlight] External group "${attrs.name}" (publicLinkEnabled=${Boolean(attrs.publicLinkEnabled)}` +
          `${attrs.publicLink ? `, link=${attrs.publicLink}` : ''})`,
      )
    }
  }

  if (opts.statusOnly) {
    const recent = await asc.request(
      'GET',
      `/v1/builds?filter[app]=${app.id}&sort=-uploadedDate&limit=6&include=buildBetaDetail,preReleaseVersion`,
    )
    const inc = recent?.included ?? []
    for (const b of recent?.data ?? []) {
      const bd = inc.find((x) => x.type === 'buildBetaDetails' && x.id === b.relationships?.buildBetaDetail?.data?.id)
      const pr = inc.find((x) => x.type === 'preReleaseVersions' && x.id === b.relationships?.preReleaseVersion?.data?.id)
      console.log(
        `[TestFlight] Build ${pr?.attributes?.version ?? '?'} (${b.attributes?.version}) · processing=${b.attributes?.processingState} · internal=${bd?.attributes?.internalBuildState ?? '?'} · external=${bd?.attributes?.externalBuildState ?? '?'} · expired=${Boolean(b.attributes?.expired)}`,
      )
    }
    return { app, groups }
  }

  if (!opts.build) throw new Error('Could not determine iOS build number (pass --build <N>).')

  let targetGroups = groups
  if (opts.groupName) {
    targetGroups = groups.filter((g) => g.attributes?.name?.toLowerCase() === opts.groupName.toLowerCase())
  } else {
    const publicGroups = groups.filter((g) => g.attributes?.publicLinkEnabled)
    if (publicGroups.length > 0) targetGroups = publicGroups
  }
  if (targetGroups.length === 0) {
    throw new Error(
      'No external/public TestFlight beta group exists in App Store Connect yet. Create an External group with Public Link enabled in App Store Connect first.',
    )
  }

  const found = await waitForValidBuild(asc, app.id, opts.marketingVersion, opts.build, opts)
  const buildId = found.build.id

  // Ensure "What to Test" notes are populated before external submission.
  try {
    await ensureWhatsNew(asc, buildId, readWhatsNew())
  } catch (err) {
    console.warn(`[TestFlight] Warning: could not update What to Test notes: ${err.message}`)
  }

  // Attach build to every target external/public group.
  for (const group of targetGroups) {
    const name = group.attributes?.name || group.id
    await asc.request('POST', `/v1/betaGroups/${group.id}/relationships/builds`, {
      data: [{ type: 'builds', id: buildId }],
    })
    console.log(`[TestFlight] Attached build ${opts.marketingVersion} (${opts.build}) to external group "${name}"`)
  }

  // Re-check externalBuildState and submit for Beta App Review if needed.
  let after = await fetchBuild(asc, app.id, opts.marketingVersion, opts.build)
  let extState = after?.betaDetail?.attributes?.externalBuildState ?? 'UNKNOWN'
  const needsSubmissionStates = new Set(['READY_FOR_BETA_SUBMISSION', 'MISSING_EXPORT_COMPLIANCE', 'READY_FOR_BETA_TESTING'])
  if (needsSubmissionStates.has(extState) || extState === 'UNKNOWN') {
    try {
      await submitBetaAppReview(asc, buildId)
      console.log(`[TestFlight] Submitted build ${opts.marketingVersion} (${opts.build}) for Beta App Review`)
    } catch (err) {
      const codes = (err.body?.errors ?? []).map((e) => e.code || '')
      if (err.status === 409) {
        console.log(`[TestFlight] Beta App Review submission already present or auto-approved (${err.message})`)
      } else if (err.status === 422 && codes.some((c) => c.includes('ANOTHER_BUILD_IN_REVIEW'))) {
        const cleared = await clearSupersededPendingReviews(asc, app.id, opts.marketingVersion, buildId, groups)
        if (cleared > 0) {
          await submitBetaAppReview(asc, buildId)
          console.log(`[TestFlight] Submitted build ${opts.marketingVersion} (${opts.build}) for Beta App Review after expiring ${cleared} older pending build(s)`)
        } else {
          throw err
        }
      } else {
        throw err
      }
    }
    after = await fetchBuild(asc, app.id, opts.marketingVersion, opts.build)
    extState = after?.betaDetail?.attributes?.externalBuildState ?? extState
  }

  // Brief settle check (subsequent builds on an already-approved marketing version often flip to IN_BETA_TESTING within ~10s).
  if (extState === 'WAITING_FOR_BETA_REVIEW' || extState === 'READY_FOR_BETA_SUBMISSION') {
    await sleep(8000)
    after = await fetchBuild(asc, app.id, opts.marketingVersion, opts.build)
    extState = after?.betaDetail?.attributes?.externalBuildState ?? extState
  }

  const publicLinks = targetGroups.map((g) => g.attributes?.publicLink).filter(Boolean)
  console.log(
    `[TestFlight] Build ${opts.marketingVersion} (${opts.build}) external status: ${extState}` +
      (publicLinks.length ? ` · public link(s): ${publicLinks.join(', ')}` : ''),
  )
  return {
    marketingVersion: opts.marketingVersion,
    buildNumber: opts.build,
    externalBuildState: extState,
    groups: targetGroups.map((g) => ({
      name: g.attributes?.name,
      publicLinkEnabled: Boolean(g.attributes?.publicLinkEnabled),
      publicLink: g.attributes?.publicLink ?? null,
    })),
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  publishToPublicTestFlight(parseArgs(process.argv.slice(2))).catch((err) => {
    console.error(`[TestFlight] ERROR: ${err.message}`)
    process.exit(1)
  })
}
