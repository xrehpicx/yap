import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { test } from 'node:test'
import { authenticate, authorizationOf, headerIn, Keys, open, parseHeader, ReplayWindow, RESYNC, seal, TO_PHONE, TO_SERVER } from '../seal.js'

const root = path.resolve(import.meta.dirname, '../../..')
const run = (from) => Buffer.from(Array.from({ length: 16 }, (_, i) => from + i))

/** The block that the tests of both Swift copies hold, read from there, so there is one of it. */
function golden(file) {
  const text = readFileSync(path.join(root, file), 'utf8')
  const block = /BEGIN GOLDEN VECTORS([\s\S]*?)END GOLDEN VECTORS/.exec(text)[1]
  return Object.fromEntries([...block.matchAll(/static let (\w+) = "([^"]*)"/g)].map(([, name, value]) => [name, value]))
}
const at = 1_800_000_000_000
const json = { 'content-type': 'application/json' }
const messages = {
  request: { direction: TO_SERVER, salt: run(0x10), instance: run(0x40), sequence: 7, timestamp: at, method: 'POST', target: '/v1/sync', headers: json, body: Buffer.from('{"text":"Pick up oat milk — 牛奶"}') },
  query: { direction: TO_SERVER, salt: run(0x20), instance: run(0x40), sequence: 4_294_967_297, timestamp: at + 250, method: 'GET', target: '/v1/remote/status?windowMinutes=30&includeCatchUp=true' },
  answer: { direction: TO_PHONE, salt: run(0x30), instance: run(0x40), sequence: 0, timestamp: at + 40, method: 'POST', target: '/v1/sync', requestSalt: run(0x10), status: 200, headers: { 'cache-control': 'no-store', 'content-type': 'application/json; charset=utf-8' }, body: Buffer.from('{"ok":true}') },
  resync: { direction: TO_PHONE, kind: RESYNC, salt: run(0x60), instance: run(0x50), sequence: 0, timestamp: at + 90_000, method: 'GET', target: '/v1/remote/status?windowMinutes=30&includeCatchUp=true', requestSalt: run(0x20), status: 200 },
}

for (const file of ['ios/YapCore/Tests/YapCoreTests/YapPhoneSyncE2EETests.swift', 'native/Tests/yap-helper-tests/PhoneSyncE2EETests.swift']) {
  test(`seals and opens the golden vectors of ${path.basename(file)} byte for byte`, () => {
    const vectors = golden(file)
    const keys = Keys.fromToken(vectors.token)
    assert.equal(keys.id.toString('hex'), vectors.keyID)
    for (const [name, message] of Object.entries(messages)) {
      const sealed = seal(keys, message)
      assert.equal(sealed.header.toString('hex'), vectors[`${name}Header`], name)
      assert.equal(sealed.body.toString('hex'), vectors[`${name}Body`], name)
      const { frame } = open(keys, Buffer.from(vectors[`${name}Header`], 'hex'), Buffer.from(vectors[`${name}Body`], 'hex'), message)
      assert.deepEqual(Buffer.from(frame.body), message.body ?? Buffer.alloc(0))
      assert.equal(frame.status, message.status ?? 0)
      assert.deepEqual({ ...frame.headers }, message.headers ?? {})
    }
  })
}

test('nothing opens after any part of it was changed', () => {
  const keys = Keys.fromToken('a token')
  const message = messages.request
  const sealed = seal(keys, message)
  for (let i = 0; i < sealed.header.length; i++) {
    const header = Buffer.from(sealed.header)
    header[i] ^= 1
    assert.throws(() => open(keys, header, sealed.body, message), `header byte ${i}`)
  }
  for (const i of [0, sealed.body.length - 1]) {
    const body = Buffer.from(sealed.body)
    body[i] ^= 1
    assert.throws(() => open(keys, sealed.header, body, message))
  }
  assert.throws(() => open(keys, sealed.header, sealed.body, { ...message, target: '/v1/logs' }))
  assert.throws(() => open(keys, sealed.header, sealed.body, { ...message, method: 'GET' }))
  assert.throws(() => open(keys, sealed.header, sealed.body, { ...message, direction: TO_PHONE }))
  assert.throws(() => authenticate(Keys.fromToken('another token'), sealed.header, message))
  assert.throws(() => open(keys, sealed.header, Buffer.alloc(3), message))
})

test('reads the header out of an Authorization value and nothing else', () => {
  const { header } = seal(Keys.fromToken('t'), messages.request)
  assert.deepEqual(headerIn(authorizationOf(header)), header)
  assert.deepEqual(headerIn(authorizationOf(header).replace('Yap-E2EE', 'yap-e2ee')), header)
  assert.equal(headerIn('Bearer abc'), null)
  assert.equal(headerIn(undefined), null)
  assert.equal(headerIn('Yap-E2EE').length, 0)
  assert.equal(headerIn('Yap-E2EE !!!').length, 0)
})

test('a message is taken once, near its time, and by this run alone', () => {
  const keys = Keys.fromToken('t')
  const now = at
  const window = new ReplayWindow({ capacity: 8 })
  const header = (overrides) => parseHeader(seal(keys, { ...messages.request, salt: undefined, ...overrides, instance: overrides?.instance ?? window.instance, salt: overrides?.salt ?? Buffer.from(crypto.getRandomValues(new Uint8Array(16))) }).header)
  const first = header({ timestamp: now })
  assert.equal(window.admit(first, now), 'accepted')
  assert.equal(window.admit(first, now), 'replayed')
  assert.ok(window.contains(first))
  assert.equal(window.admit(header({ timestamp: now, instance: Buffer.alloc(16) }), now), 'stale')
  assert.equal(window.admit(header({ timestamp: now - 5 * 60_000 - 1 }), now), 'stale')
  assert.equal(window.admit(header({ timestamp: now + 5 * 60_000 + 1 }), now), 'stale')
  // More than it remembers: what is forgotten is refused, never taken again.
  const many = Array.from({ length: 20 }, (_, i) => header({ timestamp: now + i + 1 }))
  for (const one of many) assert.equal(window.admit(one, now), 'accepted')
  for (const one of [first, ...many]) assert.notEqual(window.admit(one, now), 'accepted')
  // This clock went back past what was forgotten: another run, so nothing from before is taken.
  const before = window.instance
  assert.equal(window.admit(header({ timestamp: 1000 }), 1000), 'stale')
  assert.notDeepEqual(window.instance, before)
})
