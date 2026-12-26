import assert from 'node:assert/strict'
import { readdirSync, readFileSync, statSync } from 'node:fs'
import path from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'
import { test } from 'node:test'
import { wavOf } from '../audio.js'
import { MESSAGE, RESYNC } from '../seal.js'
import { modelServer, pairedPhone, pairOn, pairPhone, pcm, Phone, runningServer, send } from './helpers.mjs'

const transcribe = (seconds = 1, extra = {}) => ({ format: 'pcm16k', sampleRate: 16000, audioBase64: pcm(seconds).toString('base64'), ...extra })

test('pairs over the sealed exchange, and says what it is', async (t) => {
  const server = await runningServer(t, { model: await modelServer(t) })
  const { grant, matchCode, shown, knowsCode, serverKey } = await pairOn(server, { name: 'Raj‮’s\niPhone' })
  assert.ok(knowsCode)
  assert.equal(shown.matchCode, matchCode)
  assert.equal(shown.deviceName, 'Raj ’s iPhone', 'nothing a device calls itself moves the terminal’s cursor')
  assert.equal(grant.kind, 'linux-server')
  assert.equal(grant.macName, 'Test Rig')
  assert.equal(grant.macE2EEPubKey, serverKey)
  assert.match(grant.token, /^[0-9a-f]{64}$/)
  assert.equal(server.gateway.code.isActive, false, 'a code works once')
  const ping = JSON.parse((await send(server.port, { target: '/v1/ping' })).body)
  assert.deepEqual(ping, { app: 'yap', version: '1', kind: 'linux-server', macName: 'Test Rig', pairingActive: false, computeAvailable: true })
})

test('pairs nobody without a yes, the code, or knowing what it is', async (t) => {
  const server = await runningServer(t, { model: await modelServer(t) })
  assert.equal((await pairPhone(server.port, '123456')).status, 403, 'no code is live')
  assert.equal((await pairOn(server, {}, () => false)).status, 403)
  const wrong = await pairOn(server, { code: '000000x' })
  assert.deepEqual([wrong.status, wrong.knowsCode], [403, false])
  const old = await pairOn(server, { headers: {} })
  assert.equal(old.status, 426, 'an app that would take it for a Mac')
  assert.match(old.error, /Update Yap/)
  assert.equal((await pairOn(server, { tamper: { clientReveal: Buffer.alloc(32).toString('base64') } })).status, 403)
  assert.equal((await pairOn(server, { tamper: { deviceId: '../../etc' } })).status, 400)
  // `/v1/pair` sends the code in the clear. There is no such thing here.
  assert.equal((await send(server.port, { method: 'POST', target: '/v1/pair', body: Buffer.from('{}') })).status, 404)
  assert.equal(server.gateway.devices.list.length, 0)
})

test('a code ends after five wrong tries', async (t) => {
  const server = await runningServer(t, { model: await modelServer(t) })
  server.gateway.code.begin()
  for (let i = 0; i < 5; i++) assert.equal((await pairPhone(server.port, 'wrong')).status, 403)
  assert.equal(server.gateway.code.isActive, false)
})

test('says what it can do, and that it formats nothing', async (t) => {
  const { phone } = await pairedPhone(t, { model: await modelServer(t) })
  const { status, json } = await phone.request('GET', '/v1/compute/capabilities')
  assert.equal(status, 200)
  assert.equal(json.kind, 'linux-server')
  assert.deepEqual(
    [json.enabled, json.asrReady, json.formatterReady, json.supportsStreaming, json.supportsRemoteSession, json.supportsDiarization],
    [true, true, false, true, false, false])
  assert.deepEqual(json.supportsAudioFormats, ['pcm16k', 'wav'], 'only what needs no decoder, and so no file')
  assert.deepEqual([json.asrModel, json.llmModel, json.macModel], ['whisper-test', 'llm-test', 'Test GPU'])
})

test('transcribes, and polishes when that is wanted', async (t) => {
  const model = await modelServer(t, { chat: () => 'So, ship build 42 today.' })
  const { phone } = await pairedPhone(t, { model, env: { YAP_ASR_API_KEY: 'asr-key' } })
  const { json } = await phone.request('POST', '/v1/compute/transcribe', transcribe(1, { requestId: 'r1' }))
  assert.equal(json.rawText, 'so um ship build 42 today')
  assert.equal(json.formattedText, 'So, ship build 42 today.')
  assert.deepEqual([json.requestId, json.polishApplied, json.audioSeconds], ['r1', true, 1])
  assert.equal(model.seen.audio[0].authorization, 'Bearer asr-key')
  assert.ok(model.seen.audio[0].body.includes(wavOf(pcm(1))), 'the recognizer gets the samples as they were')

  for (const off of ['enablePolish', 'removeFillers', 'smartPunctuation', 'autoCapitalization']) {
    const plain = await phone.request('POST', '/v1/compute/transcribe', transcribe(1, { [off]: false }))
    assert.deepEqual([plain.json.formattedText, plain.json.polishApplied], ['so um ship build 42 today', false], off)
  }
  const wav = await phone.request('POST', '/v1/compute/transcribe', { format: 'wav', audioBase64: wavOf(pcm(2)).toString('base64') })
  assert.equal(wav.json.audioSeconds, 2)
})

test('an answer that is not what was said is thrown away', async (t) => {
  const said = 'do not send build 42 to Sarah before Friday'
  for (const answer of ['Send build 42 to Sarah before Friday.', 'Do not send build 43 to Sarah before Friday.', 'Sure! Here is a poem about builds and Fridays and Sarah for you.', '']) {
    const { phone } = await pairedPhone(t, { model: await modelServer(t, { chat: () => answer }) })
    const { json } = await phone.request('POST', '/v1/compute/polish', { text: said })
    assert.deepEqual([json.formattedText, json.polished], [said, false], answer)
  }
})

test('names a meeting, or says that it cannot', async (t) => {
  const { phone } = await pairedPhone(t, { model: await modelServer(t, { chat: (_, { messages }) => (messages.at(-1).content.includes('budget') ? 'Title: "Q3 Budget Review."\nmore' : 'I cannot do that') }) })
  assert.equal((await phone.request('POST', '/v1/compute/meeting-title', { transcript: 'A: the budget' })).json.title, 'Q3 Budget Review')
  assert.equal((await phone.request('POST', '/v1/compute/meeting-title', { transcript: 'A: hello' })).json.title, null)
})

test('answers a Mac’s prompt with the model it chose itself', async (t) => {
  const model = await modelServer(t, { chat: () => '<think>hm</think>\nA brief.' })
  const { phone } = await pairedPhone(t, { model })
  const { json } = await phone.request('POST', '/v1/compute/chat', { messages: [{ role: 'user', content: 'Brief', extra: 1 }], maxTokens: 10, model: 'other', tools: [] })
  assert.equal(json.content, 'A brief.')
  assert.deepEqual(model.seen.chats[0], { model: 'llm-test', messages: [{ role: 'user', content: 'Brief' }], max_tokens: 10, temperature: 0, stream: false })
  assert.equal((await phone.request('POST', '/v1/compute/chat', { messages: [{ role: 'tool', content: 'x' }] })).status, 400)
})

test('forwards Makima tool definitions and tool call messages when tools are provided', async (t) => {
  const toolSpec = [{ type: 'function', function: { name: 'journal_day', description: 'Read a day', parameters: { type: 'object' } } }]
  const model = await modelServer(t, {
    chat: (_, sent) => {
      if (sent.messages.some((m) => m.role === 'tool')) return 'You met Priya at 10:00 [M1].'
      return {
        content: '',
        tool_calls: [{ id: 'call_1', type: 'function', function: { name: 'journal_day', arguments: '{"day":"2026-12-19"}' } }],
      }
    },
  })
  const { phone } = await pairedPhone(t, { model })
  const step1 = await phone.request('POST', '/v1/compute/chat', {
    messages: [{ role: 'user', content: 'Catch me up' }],
    tools: toolSpec,
    toolChoice: 'auto',
    maxTokens: 256,
  })
  assert.equal(step1.status, 200)
  assert.deepEqual(step1.json.toolCalls, [{ id: 'call_1', name: 'journal_day', arguments: '{"day":"2026-12-19"}' }])
  assert.equal(model.seen.chats[0].tools.length, 1)
  assert.equal(model.seen.chats[0].tool_choice, 'auto')

  const step2 = await phone.request('POST', '/v1/compute/chat', {
    messages: [
      { role: 'user', content: 'Catch me up' },
      { role: 'assistant', content: '', tool_calls: [{ id: 'call_1', type: 'function', function: { name: 'journal_day', arguments: '{"day":"2026-12-19"}' } }] },
      { role: 'tool', tool_call_id: 'call_1', content: '{"meetings":[]}' },
    ],
    tools: toolSpec,
    maxTokens: 256,
  })
  assert.equal(step2.status, 200)
  assert.equal(step2.json.content, 'You met Priya at 10:00 [M1].')
})

test('tells speakers apart when it is set up to', async (t) => {
  const model = await modelServer(t, { transcribe: () => ({ segments: [{ speaker: 'A', start: 0, end: 1.5, text: ' hi ' }] }) })
  const without = await pairedPhone(t, { model })
  assert.equal((await without.phone.request('POST', '/v1/compute/diarize', transcribe())).json.code, 'unavailable')
  const { phone } = await pairedPhone(t, { model, env: { YAP_DIARIZE_BASE_URL: model.url } })
  assert.deepEqual((await phone.request('POST', '/v1/compute/diarize', transcribe())).json.segments, [{ speaker: 'A', start: 0, end: 1.5, text: 'hi' }])
})

test('takes a dictation a piece at a time', async (t) => {
  const model = await modelServer(t, { transcribe: (body) => (body.includes(wavOf(pcm(3))) ? 'the whole take' : 'part of it') })
  const { phone, server } = await pairedPhone(t, { model })
  const piece = (seq, extra) => phone.request('POST', '/v1/compute/stream/chunk', {
    sessionId: 's1', seq, mode: 'dictation', format: 'pcm16k', sampleRate: 16000, audioBase64: pcm(1).toString('base64'), ...extra,
  })
  assert.deepEqual((await piece(0)).json, { sessionId: 's1', seq: 0, partialText: '', acceptedBytes: 32000, bufferedSeconds: 1 })
  assert.equal((await piece(1)).json.bufferedSeconds, 2)
  assert.deepEqual([(await piece(1)).json.duplicate, (await piece(1)).json.bufferedSeconds], [true, 2])
  await sleep(100)
  assert.equal((await piece(2)).json.partialText, 'part of it')
  const { json } = await phone.request('POST', '/v1/compute/stream/finish', { sessionId: 's1', mode: 'dictation', applyPolish: false })
  assert.deepEqual([json.rawText, json.polishedText, json.audioSeconds, json.modelUsed], ['the whole take', null, 3, 'whisper-test'])
  assert.equal(server.gateway.compute.streams.count, 0)
  assert.equal((await phone.request('POST', '/v1/compute/stream/finish', { sessionId: 's1', mode: 'dictation' })).status, 404)

  assert.equal((await piece(0, { sessionId: 's2' })).status, 200)
  assert.equal((await phone.request('POST', '/v1/compute/stream/cancel', { sessionId: 's2' })).json.cancelled, true)
  for (const mode of ['ambient', 'meeting']) {
    const refused = await piece(0, { sessionId: 's3', mode })
    assert.deepEqual([refused.status, refused.json.code], [403, 'disabled'], mode)
  }
  assert.equal(server.gateway.compute.streams.count, 0)
})

test('another device cannot reach into a dictation', async (t) => {
  const { phone, server } = await pairedPhone(t, { model: await modelServer(t) })
  const body = { sessionId: 'same', seq: 0, mode: 'dictation', format: 'pcm16k', sampleRate: 16000, audioBase64: pcm(0.5).toString('base64') }
  await phone.request('POST', '/v1/compute/stream/chunk', body)
  const other = new Phone(server.port, (await pairOn(server, { id: 'phone-2' })).grant.token)
  await other.hello()
  assert.equal((await other.request('POST', '/v1/compute/stream/finish', { sessionId: 'same', mode: 'dictation' })).status, 404)
  assert.equal((await other.request('POST', '/v1/compute/stream/cancel', { sessionId: 'same' })).json.cancelled, false)
  assert.equal(server.gateway.compute.streams.count, 1)
})

test('a request is taken once, and one for another run is asked for again', async (t) => {
  const { phone } = await pairedPhone(t, { model: await modelServer(t) })
  const target = '/v1/compute/capabilities'
  const message = phone.sealed('GET', target)
  assert.equal((await phone.deliver('GET', target, message)).status, 200)
  const again = await phone.deliver('GET', target, message)
  assert.equal(again.plain, 401, 'a header that was used gets no further than one that was made up')
  assert.ok(!again.text.includes('kind'))

  const stale = await phone.deliver('GET', target, phone.sealed('GET', target, undefined, { instance: Buffer.alloc(16, 7) }))
  assert.deepEqual([stale.kind, stale.json], [RESYNC, null], 'it was not looked at')
  assert.deepEqual(stale.instance, phone.instance)
  assert.equal((await phone.deliver('GET', target, phone.sealed('GET', target, undefined, { timestamp: Date.now() - 600_000 }))).kind, RESYNC)
  assert.equal((await phone.request('GET', target)).kind, MESSAGE)
})

test('has nowhere to put anything a person said', async (t) => {
  const { phone, server } = await pairedPhone(t, { model: await modelServer(t) })
  const personal = ['/v1/sync', '/v1/logs', '/v1/telemetry', '/v1/paste', '/v1/vibes', '/v1/media', '/v1/media/abc', '/v1/trace', '/v1/remote/status', '/v1/remote/action', '/v1/remote/selection', '/v1/artwork/x']
  for (const target of personal) {
    for (const method of ['GET', 'POST']) assert.equal((await phone.request(method, target, { dictations: ['secret'] })).status, 404, `${method} ${target}`)
    assert.equal((await send(server.port, { method: 'POST', target, headers: { authorization: 'Bearer abc' }, body: Buffer.from('{}') })).status, 404)
  }
  assert.equal((await phone.request('GET', '/v1/compute/transcribe')).status, 405)
})

test('nothing is answered to a stranger, a web page, or a bearer token', async (t) => {
  const { phone, server, grant } = await pairedPhone(t, { model: await modelServer(t) })
  const target = '/v1/compute/capabilities'
  assert.equal((await send(server.port, { target })).status, 401)
  assert.equal((await send(server.port, { target, headers: { authorization: `Bearer ${grant.token}` } })).status, 401, 'the token itself is never taken')
  const stranger = new Phone(server.port, 'made up')
  assert.equal((await stranger.request('GET', target)).plain, 401)
  const refused = await send(server.port, { target: '/v1/ping', headers: { origin: 'https://example.com' } })
  assert.equal(refused.status, 403)
  assert.equal(refused.headers['x-yap-e2ee'], '2')
  // Sealed for one route, sent to another.
  const message = phone.sealed('POST', '/v1/compute/polish', { text: 'hi' })
  assert.equal((await phone.deliver('POST', '/v1/compute/chat', message)).plain, 401)
})

test('holds everybody to a size before it is read', async (t) => {
  const { phone, server } = await pairedPhone(t, { model: await modelServer(t) })
  const target = '/v1/compute/polish'
  assert.equal((await phone.request('POST', target, { text: 'x'.repeat(300_000) })).plain, 413)
  assert.equal((await phone.request('POST', target, { text: 'x'.repeat(120_000) })).json.code, 'text_too_long')
  assert.equal((await send(server.port, { method: 'POST', target: '/v1/pair/challenge', headers: { 'x-yap-accepts': 'linux-server' }, body: Buffer.alloc(20_000) })).status, 413)
  assert.equal((await phone.request('POST', '/v1/compute/transcribe', transcribe(0.01))).json.code, 'audio_too_short')
  assert.equal((await phone.request('POST', '/v1/compute/transcribe', { format: 'm4a', audioBase64: 'AAAA' })).json.code, 'unsupported_format')
  assert.equal((await phone.request('POST', '/v1/compute/transcribe', Buffer.from('not json'))).status, 400)
})

test('a model server that fails sends the device elsewhere, and its words nowhere', async (t) => {
  const { phone, server } = await pairedPhone(t, { model: await modelServer(t, { transcribe: () => 500 }) })
  const { status, json } = await phone.request('POST', '/v1/compute/transcribe', transcribe())
  assert.deepEqual([status, json.code], [503, 'unavailable'])
  assert.ok(!JSON.stringify([json, server.logged]).includes('secret'))
})

test('hears busy when every turn is taken', async (t) => {
  const release = []
  const model = await modelServer(t, { transcribe: () => new Promise((resolve) => release.push(() => resolve('done'))) })
  const { phone } = await pairedPhone(t, { model, env: { YAP_SERVER_MAX_JOBS: '1' } })
  const first = phone.request('POST', '/v1/compute/transcribe', transcribe(1, { enablePolish: false }))
  while (release.length === 0) await sleep(5)
  const second = await phone.request('POST', '/v1/compute/transcribe', transcribe())
  assert.deepEqual([second.status, second.json.code], [503, 'busy'])
  assert.equal((await phone.request('GET', '/v1/compute/capabilities')).json.busy, true)
  release[0]()
  assert.equal((await first).json.rawText, 'done')
  assert.equal((await phone.request('GET', '/v1/compute/capabilities')).json.busy, false)
})

test('a device that is unpaired is stopped at once and forgotten', async (t) => {
  let isWaiting = false
  const model = await modelServer(t, { transcribe: () => new Promise(() => { isWaiting = true }) })
  const { phone, server } = await pairedPhone(t, { model })
  const pending = phone.request('POST', '/v1/compute/transcribe', transcribe()).catch(() => 'hung up')
  while (!isWaiting) await sleep(5)
  assert.equal(server.gateway.revoke(['phone-1']).length, 1)
  await pending
  while (model.seen.aborted === 0) await sleep(5)
  assert.equal((await phone.request('GET', '/v1/compute/capabilities')).plain, 401)
  assert.equal(server.gateway.compute.slots.used, 0)

  const again = new Phone(server.port, (await pairOn(server)).grant.token)
  await again.hello()
  assert.deepEqual((await again.request('POST', '/v1/unpair', {})).json, { ok: true })
  assert.equal(server.gateway.devices.list.length, 0)
})

test('keeps nothing that was said, on disk or in the log', async (t) => {
  const model = await modelServer(t, { transcribe: () => 'zanzibar pineapple', chat: () => 'Zanzibar pineapple.' })
  const { phone, server, grant } = await pairedPhone(t, { model, env: { YAP_LLM_API_KEY: 'llm-key-1' } })
  await phone.request('POST', '/v1/compute/transcribe', transcribe())
  await phone.request('POST', '/v1/compute/polish', { text: 'zanzibar pineapple' })
  await phone.request('POST', '/v1/zanzibar?pineapple', { text: 'x' })
  const files = readdirSync(server.home).filter((name) => name !== 'control.sock')
  assert.deepEqual(files.sort(), ['devices.json', 'identity.json'])
  for (const name of files) {
    const file = path.join(server.home, name)
    assert.equal(statSync(file).mode & 0o777, 0o600, name)
    assert.doesNotMatch(readFileSync(file, 'utf8'), /zanzibar|pineapple/i)
    assert.ok(!readFileSync(file, 'utf8').includes(grant.token), 'only what the token hashes to is kept')
  }
  const log = JSON.stringify(server.logged)
  assert.doesNotMatch(log, /zanzibar|pineapple|llm-key-1|Test iPhone|phone-1/i)
  assert.ok(!log.includes(grant.token) && !log.includes(JSON.parse(readFileSync(path.join(server.home, 'devices.json'))).devices[0].tokenHash))
  assert.ok(log.includes('POST /v1/compute/transcribe'))
})

test('devices are still paired after a restart, and damaged files are not taken for empty ones', async (t) => {
  const model = await modelServer(t)
  const { server, grant } = await pairedPhone(t, { model })
  await server.stop()
  const next = await runningServer(t, { model, home: server.home })
  const phone = new Phone(next.port, grant.token)
  assert.equal((await phone.hello()).status, 200)
  assert.equal((await phone.request('GET', '/v1/compute/capabilities')).status, 200)
  await next.stop()
  const { writeFileSync } = await import('node:fs')
  writeFileSync(path.join(server.home, 'devices.json'), '{')
  await assert.rejects(runningServer(t, { model, home: server.home }))
})
