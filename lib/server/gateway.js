// The HTTP side of Yap Server. It stands where a Mac does in Yap Sync's sealed `/v1` protocol, and
// answers the compute routes alone. There is no route here that keeps, lists or returns anything a
// person said: history, notes, photos and meetings have nowhere to go, and hear 404.

import { createServer } from 'node:http'
import { RequestError } from './audio.js'
import { COMPUTE_ROUTES } from './compute.js'
import { addresses, isLocalPeer } from './net.js'
import { ACCEPTS_HEADER, CHALLENGE_PATH, FINISH_PATH, KIND, PairError } from './pair.js'
import { authenticate, HELLO_PATH, headerIn, open, parseHeader, RESYNC, seal, SEALED_ALLOWANCE, TO_PHONE, TO_SERVER } from './seal.js'
import { clean } from './text.js'

const PAIR_BODY_BYTES = 16 * 1024
const LARGE_BODY_BYTES = 2 * 1024 * 1024
const MAX_LARGE_BODIES = 2
const SMALL_BODY_MS = 15_000
const LARGE_BODY_MS = 60_000
const LINGER_MS = 1000
const APPROVAL_MS = 60_000
const ADVERTISEMENT = { 'X-Yap-E2EE': '2' }

/** An answer in the clear: only to somebody who is not known, or about how a request was sent. */
class Plain extends Error {
  constructor(status, message, { isPaired = false } = {}) {
    super(message)
    this.status = status
    this.isPaired = isPaired
  }
}

export class Gateway {
  #active = new Map()
  #largeBodies = 0
  #approval = null
  constructor({ config, identity, devices, compute, window, code, log, isPeerAllowed = isLocalPeer }) {
    Object.assign(this, { config, identity, devices, compute, window, code, log })
    this.server = createServer({
      maxHeaderSize: 16 * 1024, headersTimeout: 10_000, requestTimeout: LARGE_BODY_MS + 5000, keepAlive: false,
    }, (request, response) => this.#handle(request, response))
    this.server.maxConnections = 64
    // Anything that is not HTTP is hung up on without a word.
    this.server.on('clientError', (_, socket) => socket.destroy())
    this.server.on('connection', (socket) => {
      if (!isPeerAllowed(socket.remoteAddress)) socket.destroy()
    })
  }

  listen() {
    return new Promise((resolve, reject) => {
      this.server.once('error', reject)
      this.server.listen(this.config.port, this.config.bind, () => {
        this.server.off('error', reject)
        resolve(this.server.address().port)
      })
    })
  }

  close() {
    this.compute.streams.purge()
    for (const calls of this.#active.values()) for (const call of calls) call.abort()
    this.server.closeAllConnections()
    return new Promise((resolve) => this.server.close(resolve))
  }

  get port() {
    return this.server.address()?.port ?? this.config.port
  }

  // ---------------------------------------------------------------- one request

  async #handle(request, response) {
    const started = performance.now()
    const path = (request.url ?? '').split('?', 1)[0]
    const route = `${request.method} ${path}`
    const known = route in COMPUTE_ROUTES
      || ['GET /v1/ping', 'POST /v1/unpair', `POST ${CHALLENGE_PATH}`, `POST ${FINISH_PATH}`, `POST ${HELLO_PATH}`].includes(route)
    const caller = new AbortController()
    response.on('close', () => {
      if (!response.writableFinished) caller.abort()
    })
    let status
    try {
      if (request.headers.origin !== undefined) throw new Plain(403, 'Forbidden')
      const raw = headerIn(request.headers.authorization)
      if (raw) {
        status = await this.#sealed(request, response, { path, route, target: request.url, raw, caller })
      } else {
        const answer = await this.#open(request, { route, caller })
        status = 200
        this.#send(response, 200, JSON.stringify(answer))
      }
    } catch (error) {
      // Hung up there, or unpaired here: either way there is nobody to answer.
      if (caller.signal.aborted) return void response.destroy()
      const refusal = error instanceof Plain ? error : new Plain(500, 'Something went wrong on this server')
      // The kind of error and nothing else: a message could quote what was sent.
      if (!(error instanceof Plain)) this.log('error', { kind: error?.name ?? 'unknown' })
      status = refusal.status
      const headers = status === 401 ? { 'WWW-Authenticate': 'Bearer' } : {}
      this.#send(response, status, JSON.stringify({ error: refusal.message }), headers)
      this.#hangUp(request, response, refusal.isPaired)
    } finally {
      // A path nobody serves is not repeated: it can hold anything.
      this.log('request', { route: known ? route : 'other', status: status ?? 'gone', ms: Math.round(performance.now() - started) })
    }
  }

  #send(response, status, body, headers = {}, type = 'application/json; charset=utf-8') {
    if (response.headersSent || response.destroyed) return
    const bytes = Buffer.from(body)
    response.writeHead(status, {
      'Content-Type': type, 'Content-Length': bytes.length, 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
      ...ADVERTISEMENT, ...headers, Connection: 'close',
    })
    response.end(bytes)
  }

  /** A paired device is read from a moment longer, so that it hears why. Nothing of it is kept. */
  #hangUp(request, response, isPaired) {
    if (request.complete) return
    if (isPaired) request.resume()
    const end = () => setTimeout(() => request.destroy(), isPaired ? LINGER_MS : 0).unref()
    if (response.writableFinished) end()
    else response.once('finish', end)
  }

  #body(request, limit, { isPaired = false } = {}) {
    if (request.headers['transfer-encoding'] !== undefined) throw new Plain(411, 'Content-Length is needed', { isPaired })
    const length = Number(request.headers['content-length'] ?? 0)
    if (!Number.isSafeInteger(length) || length < 0) throw new Plain(400, 'Bad request', { isPaired })
    if (length > limit) throw new Plain(413, 'Request body is too large', { isPaired })
    const isLarge = length > LARGE_BODY_BYTES
    if (isLarge && this.#largeBodies >= MAX_LARGE_BODIES) throw new Plain(503, 'This server is busy', { isPaired })
    if (isLarge) this.#largeBodies++
    return new Promise((resolve, reject) => {
      const parts = []
      let received = 0
      const timer = setTimeout(() => done(() => reject(new Plain(408, 'Request timed out', { isPaired }))), isLarge ? LARGE_BODY_MS : SMALL_BODY_MS)
      let isDone = false
      const done = (settle) => {
        if (isDone) return
        isDone = true
        clearTimeout(timer)
        if (isLarge) this.#largeBodies--
        settle()
      }
      request.on('data', (part) => {
        if (isDone) return
        // Node holds it to its Content-Length already. This does not rest on that.
        received += part.length
        if (received > limit) return done(() => reject(new Plain(413, 'Request body is too large', { isPaired })))
        parts.push(part)
      })
      request.on('end', () => done(() => resolve(Buffer.concat(parts))))
      request.on('error', () => done(() => reject(new Plain(400, 'Bad request'))))
      request.on('close', () => done(() => reject(new Plain(400, 'Bad request'))))
    })
  }

  // ---------------------------------------------------------------- without a key

  async #open(request, { route, caller }) {
    switch (route) {
      case 'GET /v1/ping':
        return {
          app: 'yap', version: '1', kind: KIND, macName: this.config.name,
          pairingActive: this.code.isActive, computeAvailable: await this.compute.isAvailable(),
        }
      case `POST ${CHALLENGE_PATH}`: {
        // Yap from before Linux servers would take this for a Mac, and send it its history to keep.
        const accepts = String(request.headers[ACCEPTS_HEADER] ?? '').split(',').map((kind) => kind.trim())
        if (!accepts.includes(KIND)) throw new Plain(426, 'Update Yap to pair with a Linux server.')
        const body = this.#json(await this.#body(request, PAIR_BODY_BYTES))
        const answer = await this.#pairing(() => this.code.challenge(body, this.identity))
        if (!answer) throw new Plain(403, 'Invalid or expired pairing code')
        return answer
      }
      case `POST ${FINISH_PATH}`: {
        const body = this.#json(await this.#body(request, PAIR_BODY_BYTES))
        return this.#finishPairing(await this.#pairing(() => this.code.finish(body)), caller)
      }
      default:
        // `/v1/pair`, which sends the code in the clear, is one of these, and so is a bearer token.
        throw route in COMPUTE_ROUTES || route === 'POST /v1/unpair' ? new Plain(401, 'Unauthorized') : new Plain(404, 'Not found')
    }
  }

  #json(bytes) {
    try {
      const value = JSON.parse(bytes)
      if (value && typeof value === 'object' && !Array.isArray(value)) return value
    } catch {}
    throw new Plain(400, 'Invalid JSON body')
  }

  async #pairing(step) {
    try {
      return await step()
    } catch (error) {
      if (error instanceof PairError) throw new Plain(400, 'Invalid pairing request')
      throw error
    }
  }

  async #finishPairing(phone, caller) {
    if (!phone) throw new Plain(403, 'Invalid or expired pairing code')
    if (typeof phone.deviceId !== 'string' || !/^[A-Za-z0-9._:-]{1,128}$/.test(phone.deviceId)) throw new Plain(400, 'Invalid device id')
    const name = clean(phone.deviceName, 64) || 'Device'
    // Both ends show the same four digits, and a person says so on both.
    const approved = await this.#ask({ deviceName: name, matchCode: phone.matchCode }, caller.signal)
    if (!approved || caller.signal.aborted) throw new Plain(403, 'Pairing was declined on this server')
    let token
    try {
      token = this.devices.pair({ id: phone.deviceId, name, publicKey: phone.publicKey })
    } catch {
      throw new Plain(503, 'The pairing could not be saved on this server')
    }
    const { lan, tailscale } = addresses(this.config)
    this.log('paired', { devices: this.devices.list.length })
    this.onPaired?.(name)
    return phone.seal({
      token, kind: KIND, macName: this.config.name, macId: this.identity.serverId, port: this.port,
      macE2EEPubKey: this.identity.publicKey.toString('base64'),
      ...(lan ? { host: lan } : {}),
      ...(tailscale ? { tailscaleHost: tailscale } : {}),
    })
  }

  /** `onAsk` is whoever runs `yap server pair`. With nobody there, or no answer in time, it is a no. */
  #ask(question, signal) {
    if (!this.onAsk || this.#approval) return Promise.resolve(false)
    const over = new AbortController()
    return new Promise((resolve) => {
      const settle = (approved) => {
        clearTimeout(timer)
        signal.removeEventListener('abort', gone)
        this.#approval = null
        resolve(approved === true)
      }
      const gone = () => {
        settle(false)
        over.abort()
      }
      const timer = setTimeout(gone, APPROVAL_MS)
      signal.addEventListener('abort', gone)
      this.#approval = settle
      this.onAsk(question, settle, over.signal)
    })
  }
  stopAsking() {
    this.onAsk = null
    this.#approval?.(false)
  }

  // ---------------------------------------------------------------- with a key

  /** Returns the status of the answer inside the seal. */
  async #sealed(request, response, { route, path, target, raw, caller }) {
    const about = { direction: TO_SERVER, method: request.method, target }
    let device = null
    let header
    try {
      device = this.devices.owner(parseHeader(raw).keyID)
      if (device) header = authenticate(device.keys, raw, about).header
    } catch {
      device = null
    }
    if (!device || this.window.contains(header)) throw new Plain(401, 'Unauthorized')

    const answer = (status, value, kind) => {
      const sealed = seal(device.keys, {
        direction: TO_PHONE, kind, instance: this.window.instance, method: request.method, target, requestSalt: header.salt, status,
        headers: { 'cache-control': 'no-store', 'content-type': 'application/json; charset=utf-8' },
        body: Buffer.from(value === undefined ? '' : JSON.stringify(value)),
      })
      this.#send(response, 200, Buffer.concat([sealed.header, sealed.body]), {}, 'application/octet-stream')
      return status
    }

    const limit = COMPUTE_ROUTES[route] ?? (route === 'POST /v1/unpair' || route === `POST ${HELLO_PATH}` ? 1024 : null)
    if (limit === null) {
      // Answered from the header alone. Whatever came with it is neither opened nor kept.
      const isElsewhere = Object.keys(COMPUTE_ROUTES).some((one) => one.endsWith(` ${path}`))
      const status = answer(isElsewhere ? 405 : 404, { error: 'This server only transcribes and polishes', code: 'not_found' })
      this.#hangUp(request, response, true)
      return status
    }
    const body = await this.#body(request, limit + SEALED_ALLOWANCE, { isPaired: true })
    let frame
    try {
      frame = open(device.keys, raw, body, about).frame
    } catch {
      throw new Plain(400, 'Invalid sealed request', { isPaired: true })
    }
    // Does nothing here, so it may come twice and at any time: it says which run this is, and the time.
    if (route === `POST ${HELLO_PATH}`) return answer(200)
    const verdict = this.window.admit(header)
    if (verdict === 'replayed') throw new Plain(400, 'Invalid sealed request', { isPaired: true })
    if (verdict === 'stale') return answer(200, undefined, RESYNC)
    if (!this.devices.holds(device)) return answer(401, { error: 'Unauthorized' })
    if (route === 'POST /v1/unpair') {
      this.revoke([device.id], caller)
      return answer(200, { ok: true })
    }
    if (frame.body.length > limit) return answer(413, { error: 'Request body is too large', code: 'too_large' })
    this.devices.noteUsed(device)

    const calls = this.#active.get(device.id) ?? new Set()
    this.#active.set(device.id, calls.add(caller))
    try {
      const value = request.method === 'GET' ? {} : JSON.parse(frame.body)
      if (!value || typeof value !== 'object' || Array.isArray(value)) throw new SyntaxError('not an object')
      return answer(200, await this.compute.respond(route, value, { device, caller: caller.signal }))
    } catch (error) {
      if (caller.signal.aborted) throw error
      if (error instanceof RequestError) return answer(error.status, { error: error.message, code: error.code })
      if (error instanceof SyntaxError) return answer(400, { error: 'Invalid JSON body', code: 'invalid_request' })
      if (error?.name === 'TimeoutError') return answer(504, { error: 'The model server took too long', code: 'timeout' })
      this.log('error', { kind: error?.name ?? 'unknown' })
      return answer(500, { error: 'Something went wrong on this server', code: 'failed' })
    } finally {
      calls.delete(caller)
      if (calls.size === 0) this.#active.delete(device.id)
      frame.body.fill(0)
    }
  }

  /** Forgets devices, and stops what is being done for them. */
  revoke(ids, except) {
    const gone = this.devices.revoke(ids)
    for (const { id } of gone) {
      this.compute.streams.purge({ id })
      for (const call of this.#active.get(id) ?? []) if (call !== except) call.abort()
    }
    if (gone.length > 0) this.log('revoked', { devices: gone.length })
    return gone
  }
}
