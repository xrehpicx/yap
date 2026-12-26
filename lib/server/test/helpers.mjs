// What the tests of Yap Server share: a phone written from the protocol, stand-in model servers, and a
// gateway in a folder of its own.

import { createHash, createHmac, createPublicKey, diffieHellman, hkdfSync, pbkdf2Sync, createCipheriv, createDecipheriv, randomBytes } from 'node:crypto'
import { mkdtempSync, rmSync } from 'node:fs'
import http from 'node:http'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { newPrivateBytes, privateKey, publicBytes, PAIR_DOMAIN } from '../pair.js'
import { authorizationOf, Keys, MESSAGE, open, seal, TO_PHONE, TO_SERVER, u32 } from '../seal.js'
import { start } from '../cli.js'

export function temporaryHome(t) {
  const home = mkdtempSync(path.join(tmpdir(), 'yapsrv-'))
  t.after(() => rmSync(home, { recursive: true, force: true }))
  return home
}

/** A model server that says what it is told to. `seen` holds what it was sent. */
export async function modelServer(t, { transcribe = () => 'so um ship build 42 today', chat = (text) => text } = {}) {
  const seen = { audio: [], chats: [], aborted: 0 }
  const server = http.createServer(async (request, response) => {
    response.on('close', () => {
      if (!response.writableFinished) seen.aborted++
    })
    const parts = []
    for await (const part of request) parts.push(part)
    const body = Buffer.concat(parts)
    const json = (value) => response.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify(value))
    if (request.url === '/v1/models') return json({ data: [] })
    if (request.url === '/v1/audio/transcriptions') {
      seen.audio.push({ body, authorization: request.headers.authorization })
      const answer = await transcribe(body, seen)
      if (typeof answer === 'number') return response.writeHead(answer).end('secret words in an error')
      return json(typeof answer === 'string' ? { text: answer } : answer)
    }
    if (request.url === '/v1/chat/completions') {
      const sent = JSON.parse(body)
      seen.chats.push(sent)
      const said = /"""\n([\s\S]*)\n"""$/.exec(sent.messages.at(-1).content)?.[1] ?? sent.messages.at(-1).content
      const reply = await chat(said, sent)
      return json({ choices: [{ message: reply && typeof reply === 'object' ? reply : { content: reply } }] })
    }
    response.writeHead(404).end()
  })
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
  t.after(() => {
    server.closeAllConnections()
    server.close()
  })
  return { url: `http://127.0.0.1:${server.address().port}`, seen }
}

export async function runningServer(t, { model, env = {}, home = temporaryHome(t) } = {}) {
  const logged = []
  const server = await start(home, {
    env: {
      YAP_SERVER_NAME: 'Test Rig', YAP_SERVER_PORT: '0', YAP_SERVER_BIND: '127.0.0.1', YAP_SERVER_HARDWARE: 'Test GPU',
      ...(model ? { YAP_ASR_BASE_URL: model.url, YAP_ASR_MODEL: 'whisper-test', YAP_LLM_BASE_URL: model.url, YAP_LLM_MODEL: 'llm-test' } : {}),
      ...env,
    },
    write: (event, fields = {}) => logged.push({ event, ...fields }),
  })
  t.after(() => server.stop())
  return { ...server, home, logged }
}

/** One HTTP request, as bytes. */
export function send(port, { method = 'GET', target, headers = {}, body = Buffer.alloc(0) }) {
  return new Promise((resolve, reject) => {
    const request = http.request({ host: '127.0.0.1', port, method, path: target, headers: { 'content-length': body.length, ...headers }, agent: false }, async (response) => {
      const parts = []
      try {
        for await (const part of response) parts.push(part)
      } catch (error) {
        return reject(error)
      }
      resolve({ status: response.statusCode, headers: response.headers, body: Buffer.concat(parts) })
    })
    request.on('error', reject)
    request.end(body)
  })
}

const sha = (value) => createHash('sha256').update(value).digest()
const agree = (mine, theirs) => diffieHellman({
  privateKey: mine,
  publicKey: createPublicKey({ key: Buffer.concat([Buffer.from('302a300506032b656e032100', 'hex'), theirs]), format: 'der', type: 'spki' }),
})

/** The iPhone's half of pairing v2. */
export async function pairPhone(port, code, { name = 'Test iPhone', id = 'phone-1', headers = { 'x-yap-accepts': 'linux-server' }, tamper } = {}) {
  const [ephemeral, lasting] = [privateKey(newPrivateBytes()), privateKey(newPrivateBytes())]
  const [nonce, reveal] = [randomBytes(32), randomBytes(32)]
  const commitment = sha(Buffer.concat([Buffer.from(`${PAIR_DOMAIN}/commit`), reveal]))
  const challenge = {
    clientEphemeralPubKey: publicBytes(ephemeral).toString('base64'), clientNonce: nonce.toString('base64'),
    clientCommitment: commitment.toString('base64'),
  }
  const challenged = await send(port, { method: 'POST', target: '/v1/pair/challenge', headers, body: Buffer.from(JSON.stringify(challenge)) })
  if (challenged.status !== 200) return { status: challenged.status, error: JSON.parse(challenged.body).error }
  const answer = JSON.parse(challenged.body)
  const bytes = (value) => Buffer.from(value, 'base64')
  const parts = [publicBytes(ephemeral), nonce, commitment, bytes(answer.macEphemeralPubKey), bytes(answer.macNonce), bytes(answer.macE2EEPubKey), Buffer.from(answer.macId)]
  const transcript = Buffer.concat([Buffer.from(PAIR_DOMAIN), ...parts.flatMap((part) => [u32(part.length), part])])
  const secret = Buffer.concat([agree(ephemeral, bytes(answer.macEphemeralPubKey)), agree(ephemeral, bytes(answer.macE2EEPubKey))])
  const salt = sha(transcript)
  const pairKey = pbkdf2Sync(Buffer.concat([secret, Buffer.from(code)]), salt, 200_000, 32, 'sha256')
  const proof = (label) => createHmac('sha256', pairKey).update(label).update(transcript).digest()
  const knowsCode = proof('yap-pair-v2-mac').equals(bytes(answer.macProof))
  const key = (purpose, extra = Buffer.alloc(0)) => Buffer.from(hkdfSync('sha256', Buffer.concat([pairKey, extra]), salt, `${PAIR_DOMAIN}/${purpose}`, 32))
  const matchCode = String(Buffer.from(hkdfSync('sha256', secret, salt, Buffer.concat([Buffer.from('yap-pair-v2-sas'), reveal]), 8)).readBigUInt64BE() % 10_000n).padStart(4, '0')

  const introduction = { deviceId: id, deviceName: name, phoneE2EEPubKey: publicBytes(lasting).toString('base64'), clientReveal: reveal.toString('base64'), ...tamper }
  const iv = randomBytes(12)
  const cipher = createCipheriv('chacha20-poly1305', key('to-mac'), iv, { authTagLength: 16 })
  cipher.setAAD(transcript)
  const sealed = Buffer.concat([iv, cipher.update(JSON.stringify(introduction)), cipher.final(), cipher.getAuthTag()])
  const finish = { macNonce: answer.macNonce, clientProof: proof('yap-pair-v2-client').toString('base64'), sealed: sealed.toString('base64') }
  const finished = await send(port, { method: 'POST', target: '/v1/pair/finish', body: Buffer.from(JSON.stringify(finish)) })
  if (finished.status !== 200) return { status: finished.status, error: JSON.parse(finished.body).error, knowsCode, matchCode }
  const box = bytes(JSON.parse(finished.body).sealed)
  const decipher = createDecipheriv('chacha20-poly1305', key('to-phone', agree(lasting, bytes(answer.macE2EEPubKey))), box.subarray(0, 12), { authTagLength: 16 })
  decipher.setAAD(transcript)
  decipher.setAuthTag(box.subarray(-16))
  const grant = JSON.parse(Buffer.concat([decipher.update(box.subarray(12, -16)), decipher.final()]))
  return { status: 200, grant, matchCode, knowsCode, serverKey: answer.macE2EEPubKey }
}

/** A paired device that seals what it sends. */
export class Phone {
  constructor(port, token) {
    Object.assign(this, { port, keys: Keys.fromToken(token), instance: Buffer.alloc(16), sequence: 0 })
  }
  sealed(method, target, value, overrides = {}) {
    const body = value === undefined ? Buffer.alloc(0) : Buffer.isBuffer(value) ? value : Buffer.from(JSON.stringify(value))
    return seal(this.keys, {
      direction: TO_SERVER, kind: MESSAGE, instance: this.instance, sequence: ++this.sequence, method, target, headers: {}, body, ...overrides,
    })
  }
  async deliver(method, target, message) {
    const answer = await send(this.port, { method, target, headers: { authorization: authorizationOf(message.header) }, body: message.body })
    const plain = { plain: answer.status, headers: answer.headers }
    if (answer.status !== 200) return { ...plain, text: answer.body.toString() }
    const { header, frame } = open(this.keys, answer.body.subarray(0, 104), answer.body.subarray(104), { direction: TO_PHONE, method, target, requestSalt: message.salt })
    return { ...plain, kind: header.kind, instance: Buffer.from(header.instance), status: frame.status, json: frame.body.length ? JSON.parse(frame.body) : null }
  }
  async hello() {
    const answer = await this.deliver('POST', '/v1/e2ee', this.sealed('POST', '/v1/e2ee'))
    if (answer.instance) this.instance = answer.instance
    return answer
  }
  request(method, target, value) {
    return this.deliver(method, target, this.sealed(method, target, value))
  }
}

/** A server with one phone paired to it, the approval given by the test. */
export async function pairedPhone(t, options) {
  const server = await runningServer(t, options)
  const { grant } = await pairOn(server)
  const phone = new Phone(server.port, grant.token)
  await phone.hello()
  return { server, phone, grant }
}
export async function pairOn(server, options, approve = () => true) {
  const { code } = server.gateway.code.begin()
  let shown
  server.gateway.onAsk = (question, settle) => {
    shown = question
    settle(approve(question))
  }
  const result = await pairPhone(server.port, options?.code ?? code, options)
  server.gateway.onAsk = null
  return { ...result, shown }
}

export const pcm = (seconds, value = 1000) => {
  const buffer = Buffer.alloc(Math.round(seconds * 16_000) * 2)
  for (let i = 0; i < buffer.length; i += 2) buffer.writeInt16LE(value, i)
  return buffer
}
