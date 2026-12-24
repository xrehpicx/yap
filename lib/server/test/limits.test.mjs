import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import http from 'node:http'
import { setTimeout as sleep } from 'node:timers/promises'
import { test } from 'node:test'
import { Backend } from '../backends.js'
import { Compute } from '../compute.js'
import { StreamStore } from '../streams.js'
import { pcm } from './helpers.mjs'

test('an answer without a length is let go of once it is too long', async (t) => {
  const piece = Buffer.alloc(64 * 1024, 'a')
  let sent = 0
  let isEndless = true
  const server = http.createServer(async (request, response) => {
    request.resume()
    response.writeHead(200, { 'content-type': 'application/json' })
    if (!isEndless) {
      response.write('{"text":"ship ')
      return response.end('build 42"}')
    }
    while (!response.destroyed) {
      sent += piece.length
      if (!response.write(piece)) await Promise.race([new Promise((resolve) => response.once('drain', resolve)), sleep(50)])
    }
  })
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
  t.after(() => {
    server.closeAllConnections()
    server.close()
  })
  const backend = new Backend({ url: `http://127.0.0.1:${server.address().port}`, model: 'm' })
  const ask = () => backend.transcribe(Buffer.alloc(44), { signal: AbortSignal.timeout(20_000) })
  await assert.rejects(ask(), { status: 503, code: 'unavailable', message: 'The model server sent too much' })
  await sleep(100)
  const atTheEnd = sent
  await sleep(200)
  assert.equal(sent, atTheEnd, 'the connection is closed, not left running')
  isEndless = false
  assert.equal(await ask(), 'ship build 42', 'in pieces, and whole')
})

test('audio that is not kept is overwritten', async () => {
  const heard = []
  const asr = {
    model: 'm', isReady: async () => true,
    transcribe: async (wav) => {
      heard.push({ wav, wasThere: wav.subarray(44).some((byte) => byte !== 0) })
      return 'words'
    },
  }
  const given = []
  class Watched extends StreamStore {
    append(device, session, seq, audio) {
      given.push(audio)
      return super.append(device, session, seq, audio)
    }
  }
  const streams = new Watched({ max: 1 })
  const compute = new Compute({ name: 'Rig', hardware: 'Test', maxJobs: 1 }, { asr }, { streams })
  const context = { device: { id: 'phone' }, caller: new AbortController().signal }
  const piece = (seq, seconds, sessionId = 's1') => compute.respond('POST /v1/compute/stream/chunk', {
    sessionId, seq, mode: 'dictation', format: 'pcm16k', sampleRate: 16000, audioBase64: pcm(seconds).toString('base64'),
  }, context)
  const isBlank = (buffer) => buffer.every((byte) => byte === 0)

  await piece(0, 2)
  assert.equal(isBlank(given[0]), false, 'the stream still needs it')
  assert.equal((await piece(0, 2)).duplicate, true)
  assert.equal(isBlank(given[1]), true, 'one it has already')
  await assert.rejects(piece(0, 2, 's2'), { code: 'busy' })
  assert.equal(isBlank(given[2]), true, 'one there is no room for')

  while (heard.length === 0) await sleep(5)
  await sleep(20)
  assert.equal(heard[0].wasThere, true)
  assert.equal(isBlank(heard[0].wav), true, 'what a preview was read from')
  streams.purge()
  assert.equal(isBlank(given[0]), true)
})

test('the Compose file quotes what comes from the environment', () => {
  const file = readFileSync(new URL('../../../docker/yap-server/docker-compose.yml', import.meta.url), 'utf8')
  const uses = file.split('\n').flatMap((line) => [...line.matchAll(/\S*\$\$\{[^}]+\}\S*/g)].map(([word]) => word))
  assert.equal(uses.length, 5)
  for (const word of uses) assert.match(word, /^"[^"]*"$/, word)
})
