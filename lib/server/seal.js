// Sealed Yap Sync (E2EE v2) in Node: the same envelope as YapPhoneSyncE2EE.swift (iPhone) and
// PhoneSyncE2EE.swift (Mac), byte for byte. Those files say why it is built the way it is. All three
// are held to the golden vectors of scripts/phone-sync-e2ee-vectors.mjs.

import { createCipheriv, createDecipheriv, createHash, createHmac, hkdfSync, randomBytes, timingSafeEqual } from 'node:crypto'

export const DOMAIN = 'yap.phone-sync.e2ee.v2'
export const VERSION = 2
export const SCHEME = 'Yap-E2EE'
export const HELLO_PATH = '/v1/e2ee'
export const TO_SERVER = 1
export const TO_PHONE = 2
export const MESSAGE = 0
export const RESYNC = 1
export const HEADER_BYTES = 104
export const TAG_BYTES = 16
/** What a sealed body may hold beyond its contents: the tag and the headers inside. */
export const SEALED_ALLOWANCE = 4096
export const MAX_SKEW_MS = 5 * 60 * 1000

const FIELD_BYTES = 72
const EPOCH = 1
const MAX_HEADERS = 32
const MAX_NAME_BYTES = 64
const MAX_VALUE_BYTES = 4096
const domain = Buffer.from(DOMAIN)

export const u16 = (n) => {
  const b = Buffer.alloc(2)
  b.writeUInt16BE(n)
  return b
}
export const u32 = (n) => {
  const b = Buffer.alloc(4)
  b.writeUInt32BE(n)
  return b
}
export const u64 = (n) => {
  const b = Buffer.alloc(8)
  b.writeBigUInt64BE(BigInt(n))
  return b
}

export const sha256 = (data) => createHash('sha256').update(data).digest()
export const hkdf = (key, salt, info, bytes) => Buffer.from(hkdfSync('sha256', key, salt, info, bytes))
export const equal = (a, b) => a.length === b.length && timingSafeEqual(a, b)

/** Says what was wrong with a message, never what was in it. */
export class SealError extends Error {}

const directionName = (direction) => (direction === TO_SERVER ? 'to-mac' : 'to-phone')

/** What both sides work out from a pairing. `root` is the SHA-256 of the token, all a server keeps. */
export class Keys {
  #root
  constructor(root) {
    if (!Buffer.isBuffer(root) || root.length !== 32) throw new SealError('bad key')
    this.#root = root
    this.id = this.#derive('key-id', 16)
  }
  static fromToken(token) {
    return new Keys(sha256(token))
  }
  static fromHash(hex) {
    if (!/^[0-9a-f]{64}$/.test(hex ?? '')) throw new SealError('bad key')
    return new Keys(Buffer.from(hex, 'hex'))
  }
  #derive(purpose, bytes) {
    return hkdf(this.#root, domain, Buffer.concat([Buffer.from(`${DOMAIN}/${purpose}`), u32(EPOCH)]), bytes)
  }
  header(direction) {
    return this.#derive(`header/${directionName(direction)}`, 32)
  }
  record(direction, salt) {
    return hkdf(this.#derive(`body/${directionName(direction)}`, 32), salt, Buffer.from(`${DOMAIN}/record`), 32)
  }
}

function fieldsOf(h) {
  return Buffer.concat([
    Buffer.from([VERSION, h.direction, h.kind, 0]), u32(EPOCH), h.keyID, h.salt, h.instance, u64(h.sequence), u64(h.timestamp),
  ])
}

function contextOf(fields, { method, target, requestSalt = Buffer.alloc(0) }) {
  const parts = [Buffer.from(method), Buffer.from(target), requestSalt]
  return Buffer.concat([domain, fields, ...parts.flatMap((part) => [u32(part.length), part])])
}

const nonceOf = (sequence) => Buffer.concat([Buffer.alloc(4), u64(sequence)])

/** Reads the fields without believing them: see `authenticate`. */
export function parseHeader(raw) {
  if (raw.length !== HEADER_BYTES) throw new SealError('malformed')
  if (raw[0] !== VERSION) throw new SealError('unsupported version')
  if ((raw[1] !== TO_SERVER && raw[1] !== TO_PHONE) || raw[2] > RESYNC || raw[3] !== 0) throw new SealError('malformed')
  if (raw.readUInt32BE(4) !== EPOCH) throw new SealError('wrong epoch')
  return {
    direction: raw[1],
    kind: raw[2],
    keyID: raw.subarray(8, 24),
    salt: raw.subarray(24, 40),
    instance: raw.subarray(40, 56),
    sequence: raw.readBigUInt64BE(56),
    timestamp: raw.readBigUInt64BE(64),
  }
}

/** The header in an `Authorization` value: null for another scheme, empty when it holds none. */
export function headerIn(authorization) {
  const match = /^\s*(\S+)(?:\s+(.*\S))?\s*$/.exec(authorization ?? '')
  if (!match || match[1].toLowerCase() !== SCHEME.toLowerCase()) return null
  if (!/^[A-Za-z0-9+/]{139}=$/.test(match[2] ?? '')) return Buffer.alloc(0)
  return Buffer.from(match[2], 'base64')
}

export const authorizationOf = (header) => `${SCHEME} ${header.toString('base64')}`

function encodeFrame({ status = 0, headers = {}, body = Buffer.alloc(0) }) {
  const names = Object.keys(headers).sort()
  const parts = [u16(status), u16(names.length)]
  for (const name of names) {
    for (const text of [name, String(headers[name])]) {
      const bytes = Buffer.from(text)
      parts.push(u16(bytes.length), bytes)
    }
  }
  return Buffer.concat([...parts, body])
}

function decodeFrame(data) {
  let at = 0
  const take = (count) => {
    if (at + count > data.length) throw new SealError('malformed')
    at += count
    return data.subarray(at - count, at)
  }
  const number = () => take(2).readUInt16BE()
  const status = number()
  const count = number()
  if (status > 999 || count > MAX_HEADERS) throw new SealError('malformed')
  const headers = Object.create(null)
  for (let i = 0; i < count; i++) {
    const nameBytes = take(number())
    const value = take(number())
    const name = nameBytes.toString('latin1')
    const isName = nameBytes.length <= MAX_NAME_BYTES && /^[a-z0-9-]+$/.test(name)
    const isValue = value.length <= MAX_VALUE_BYTES && value.every((byte) => byte >= 0x20 && byte !== 0x7f)
    if (!isName || !isValue || name in headers) throw new SealError('malformed')
    headers[name] = value.toString('utf8')
  }
  return { status, headers, body: data.subarray(at) }
}

/** `message`: direction, kind, instance, sequence, timestamp, method, target, requestSalt, and the frame. */
export function seal(keys, message) {
  const header = { kind: MESSAGE, salt: randomBytes(16), sequence: 0, timestamp: Date.now(), ...message, keyID: keys.id }
  const fields = fieldsOf(header)
  const context = contextOf(fields, message)
  const tag = createHmac('sha256', keys.header(header.direction)).update(context).digest()
  const cipher = createCipheriv('chacha20-poly1305', keys.record(header.direction, header.salt), nonceOf(header.sequence), {
    authTagLength: TAG_BYTES,
  })
  cipher.setAAD(context)
  const body = Buffer.concat([cipher.update(encodeFrame(message)), cipher.final(), cipher.getAuthTag()])
  return { header: Buffer.concat([fields, tag]), body, salt: header.salt }
}

/** Whether the holder of the key made this header for this route: known before the body has arrived. */
export function authenticate(keys, raw, { direction, method, target, requestSalt }) {
  const header = parseHeader(raw)
  if (header.direction !== direction) throw new SealError('wrong direction')
  if (!equal(header.keyID, keys.id)) throw new SealError('unknown key')
  const context = contextOf(raw.subarray(0, FIELD_BYTES), { method, target, requestSalt })
  const tag = createHmac('sha256', keys.header(direction)).update(context).digest()
  if (!equal(tag, raw.subarray(FIELD_BYTES))) throw new SealError('not authentic')
  return { header, context }
}

export function open(keys, raw, body, about) {
  const { header, context } = authenticate(keys, raw, about)
  if (body.length < TAG_BYTES) throw new SealError('malformed')
  const decipher = createDecipheriv(
    'chacha20-poly1305', keys.record(about.direction, header.salt), nonceOf(header.sequence), { authTagLength: TAG_BYTES })
  decipher.setAAD(context)
  decipher.setAuthTag(body.subarray(body.length - TAG_BYTES))
  let plain
  try {
    plain = Buffer.concat([decipher.update(body.subarray(0, body.length - TAG_BYTES)), decipher.final()])
  } catch {
    throw new SealError('not authentic')
  }
  return { header, frame: decodeFrame(plain) }
}

/**
 * Takes each message once, and only near the time it was sealed. A bounded number is remembered for
 * each pairing; when there are more, the oldest are forgotten together with every message as old as
 * they are, so one that was taken is never taken again. `instance` changes with every start.
 */
export class ReplayWindow {
  #seen = new Map()
  constructor({ capacity = 4096, maxKeys = 64 } = {}) {
    this.capacity = capacity
    this.maxKeys = maxKeys
    this.instance = randomBytes(16)
  }
  contains(header) {
    return header.instance.equals(this.instance)
      && Boolean(this.#seen.get(header.keyID.toString('hex'))?.salts.has(header.salt.toString('hex')))
  }
  /** `accepted`, `replayed`, or `stale`: sealed for another run, or too long ago, or too far ahead. */
  admit(header, now = Date.now()) {
    if (!header.instance.equals(this.instance)) return 'stale'
    const key = header.keyID.toString('hex')
    const salt = header.salt.toString('hex')
    const time = Number(header.timestamp)
    const mine = this.#seen.get(key) ?? { salts: new Map(), floor: 0 }
    if (mine.salts.has(salt)) return 'replayed'
    // This clock went back past what has been forgotten: start over as another instance.
    if (mine.floor - now > MAX_SKEW_MS) return this.#restart()
    if (Math.abs(time - now) > MAX_SKEW_MS || time <= mine.floor) return 'stale'
    if (!this.#seen.has(key) && this.#seen.size >= this.maxKeys) return this.#restart()
    this.#seen.set(key, mine)
    if (mine.salts.size >= this.capacity) {
      const times = [...mine.salts.values()].sort((a, b) => a - b)
      mine.floor = times[Math.floor((times.length - 1) / 4)]
      for (const [old, at] of mine.salts) if (at <= mine.floor) mine.salts.delete(old)
      if (time <= mine.floor) return 'stale'
    }
    mine.salts.set(salt, time)
    return 'accepted'
  }
  #restart() {
    this.#seen.clear()
    this.instance = randomBytes(16)
    return 'stale'
  }
}
