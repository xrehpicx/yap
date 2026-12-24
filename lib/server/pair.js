// Pairing v2, the server's end (`MacSession` in YapPhoneSyncPairV2.swift), and the one code that may
// be live. The server stands where the Mac does, so the names on the wire are the Mac's.
//
// The code is short, so what the server answers a challenge with is enough to work it out at home.
// That is why a person compares the four digits on both screens before anything is paired.

import {
  createCipheriv, createDecipheriv, createHmac, createPrivateKey, createPublicKey, diffieHellman, generateKeyPairSync,
  pbkdf2, randomBytes, randomInt,
} from 'node:crypto'
import { promisify } from 'node:util'
import { equal, hkdf, sha256, u32 } from './seal.js'

export const PAIR_DOMAIN = 'yap.phone-sync.pair.v2'
export const CHALLENGE_PATH = '/v1/pair/challenge'
export const FINISH_PATH = '/v1/pair/finish'
/** Said by a client that knows what a compute-only server is. Without it, one is taken for a Mac. */
export const ACCEPTS_HEADER = 'x-yap-accepts'
export const KIND = 'linux-server'
export const CODE_LIFETIME_MS = 5 * 60 * 1000

const ITERATIONS = 200_000
const MAC_LABEL = 'yap-pair-v2-mac'
const CLIENT_LABEL = 'yap-pair-v2-client'
const MATCH_LABEL = 'yap-pair-v2-sas'
const stretch = promisify(pbkdf2)

export class PairError extends Error {}

// ---------------------------------------------------------------- X25519

const SPKI = Buffer.from('302a300506032b656e032100', 'hex')
const PKCS8 = Buffer.from('302e020100300506032b656e04220420', 'hex')

export function privateKey(raw) {
  return createPrivateKey({ key: Buffer.concat([PKCS8, raw]), format: 'der', type: 'pkcs8' })
}
export function publicBytes(key) {
  return createPublicKey(key).export({ format: 'der', type: 'spki' }).subarray(SPKI.length)
}
export function newPrivateBytes() {
  return generateKeyPairSync('x25519').privateKey.export({ format: 'der', type: 'pkcs8' }).subarray(PKCS8.length)
}
function agree(mine, theirs) {
  let shared
  try {
    const publicKey = createPublicKey({ key: Buffer.concat([SPKI, theirs]), format: 'der', type: 'spki' })
    shared = diffieHellman({ privateKey: mine, publicKey })
  } catch {
    throw new PairError('not authentic')
  }
  // What a key made to agree on nothing gives.
  if (shared.every((byte) => byte === 0)) throw new PairError('not authentic')
  return shared
}

// ---------------------------------------------------------------- the exchange

/** Base64 as Swift's `Data` writes it, of exactly `bytes` bytes when that is said. */
export function data(value, bytes) {
  if (typeof value !== 'string' || value.length > 64 * 1024 || !/^[A-Za-z0-9+/]*={0,2}$/.test(value)) throw new PairError('malformed')
  const decoded = Buffer.from(value, 'base64')
  if (bytes !== undefined && decoded.length !== bytes) throw new PairError('malformed')
  return decoded
}

async function secretsOf(shared, code, transcript) {
  const salt = sha256(transcript)
  const pairKey = await stretch(Buffer.concat([shared, Buffer.from(code)]), salt, ITERATIONS, 32, 'sha256')
  const messageKey = (purpose, extra = Buffer.alloc(0)) =>
    hkdf(Buffer.concat([pairKey, extra]), salt, Buffer.from(`${PAIR_DOMAIN}/${purpose}`), 32)
  return {
    proof: (label) => createHmac('sha256', pairKey).update(label).update(transcript).digest(),
    seal(plain, purpose, extra) {
      const nonce = randomBytes(12)
      const cipher = createCipheriv('chacha20-poly1305', messageKey(purpose, extra), nonce, { authTagLength: 16 })
      cipher.setAAD(transcript)
      return Buffer.concat([nonce, cipher.update(plain), cipher.final(), cipher.getAuthTag()])
    },
    open(sealed, purpose, extra) {
      if (sealed.length < 28) throw new PairError('not authentic')
      const decipher = createDecipheriv('chacha20-poly1305', messageKey(purpose, extra), sealed.subarray(0, 12), { authTagLength: 16 })
      decipher.setAAD(transcript)
      decipher.setAuthTag(sealed.subarray(-16))
      try {
        return Buffer.concat([decipher.update(sealed.subarray(12, -16)), decipher.final()])
      } catch {
        throw new PairError('not authentic')
      }
    },
    matchCode(reveal) {
      const bytes = hkdf(shared, salt, Buffer.concat([Buffer.from(MATCH_LABEL), reveal]), 8)
      return String(bytes.readBigUInt64BE() % 10_000n).padStart(4, '0')
    },
  }
}

/** One phone's try, between its two requests. `lasting` is this server's own key. */
export async function answerChallenge(request, { code, serverId, lasting }) {
  const client = data(request?.clientEphemeralPubKey, 32)
  const clientNonce = data(request.clientNonce, 32)
  const commitment = data(request.clientCommitment, 32)
  const ephemeral = privateKey(newPrivateBytes())
  const nonce = randomBytes(32)
  const parts = [client, clientNonce, commitment, publicBytes(ephemeral), nonce, publicBytes(lasting), Buffer.from(serverId)]
  const transcript = Buffer.concat([Buffer.from(PAIR_DOMAIN), ...parts.flatMap((part) => [u32(part.length), part])])
  const secrets = await secretsOf(Buffer.concat([agree(ephemeral, client), agree(lasting, client)]), code, transcript)
  return {
    nonce,
    response: {
      macEphemeralPubKey: parts[3].toString('base64'),
      macNonce: nonce.toString('base64'),
      macE2EEPubKey: parts[5].toString('base64'),
      macId: serverId,
      macProof: secrets.proof(MAC_LABEL).toString('base64'),
    },
    /** Throws unless the phone knows the code and reveals what it had committed to. */
    verify(finish) {
      if (!equal(data(finish?.clientProof), secrets.proof(CLIENT_LABEL))) throw new PairError('not authentic')
      let introduction
      try {
        introduction = JSON.parse(secrets.open(data(finish.sealed), 'to-mac'))
      } catch {
        throw new PairError('not authentic')
      }
      const reveal = data(introduction.clientReveal, 32)
      if (!equal(sha256(Buffer.concat([Buffer.from(`${PAIR_DOMAIN}/commit`), reveal])), commitment)) throw new PairError('not authentic')
      const phoneKey = data(introduction.phoneE2EEPubKey, 32)
      const shared = agree(lasting, phoneKey)
      return {
        deviceId: introduction.deviceId,
        deviceName: introduction.deviceName,
        publicKey: phoneKey.toString('base64'),
        matchCode: secrets.matchCode(reveal),
        seal: (grant) => ({ sealed: secrets.seal(Buffer.from(JSON.stringify(grant)), 'to-phone', shared).toString('base64') }),
      }
    },
  }
}

// ---------------------------------------------------------------- the code

/** The one pairing code that may be live: six digits, five minutes, one use, five wrong tries. */
export class PairingCode {
  static maxChallenges = 20
  static maxSessions = 4
  static maxFailures = 5
  #active = null
  constructor({ now = Date.now, makeCode = () => String(randomInt(1_000_000)).padStart(6, '0') } = {}) {
    this.now = now
    this.makeCode = makeCode
  }
  begin() {
    this.#active = { code: this.makeCode(), expiresAt: this.now() + CODE_LIFETIME_MS, challenges: 0, failures: 0, sessions: [] }
    return { code: this.#active.code, expiresAt: this.#active.expiresAt }
  }
  cancel() {
    this.#active = null
  }
  get isActive() {
    return this.#live() !== null
  }
  #live() {
    if (this.#active && this.now() >= this.#active.expiresAt) this.#active = null
    return this.#active
  }
  /** Null without a live code, or when it was tried too often. */
  async challenge(request, identity) {
    const active = this.#live()
    if (!active) return null
    if (++active.challenges > PairingCode.maxChallenges) {
      this.cancel()
      return null
    }
    const session = await answerChallenge(request, { ...identity, code: active.code })
    // The code may have ended while the session was being made.
    if (this.#live() !== active) return null
    active.sessions = [...active.sessions.slice(1 - PairingCode.maxSessions), session]
    return session.response
  }
  /** The phone that finished a session. The code is used up by the first one that knows it. */
  finish(request) {
    const active = this.#live()
    if (!active) return null
    const nonce = data(request?.macNonce)
    const session = active.sessions.find((one) => equal(one.nonce, nonce))
    if (!session) return null
    active.sessions = active.sessions.filter((one) => one !== session)
    try {
      const phone = session.verify(request)
      this.cancel()
      return phone
    } catch {
      if (++active.failures >= PairingCode.maxFailures) this.cancel()
      return null
    }
  }
}
