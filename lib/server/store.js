// This server's own key, and the devices that are paired with it.

import { randomBytes } from 'node:crypto'
import path from 'node:path'
import { readPrivate, writePrivate } from './config.js'
import { newPrivateBytes, privateKey, publicBytes } from './pair.js'
import { equal, Keys, sha256 } from './seal.js'

export const MAX_DEVICES = 12

/** Made once. One that cannot be read is an error: another in its place would be another server. */
export function loadIdentity(home) {
  const file = path.join(home, 'identity.json')
  let saved = readPrivate(file)
  if (!saved) {
    saved = { version: 1, privateKey: newPrivateBytes().toString('base64') }
    writePrivate(file, saved)
  }
  const raw = Buffer.from(saved.privateKey ?? '', 'base64')
  if (raw.length !== 32) throw new Error(`${file} is damaged`)
  const lasting = privateKey(raw)
  const key = publicBytes(lasting)
  return { lasting, publicKey: key, serverId: `linux-${sha256(key).toString('hex').slice(0, 32)}` }
}

/** A change counts once it is on disk, and not before. */
export class DeviceStore {
  #devices
  constructor(home) {
    this.file = path.join(home, 'devices.json')
    const saved = readPrivate(this.file)
    if (saved && !Array.isArray(saved.devices)) throw new Error(`${this.file} is damaged`)
    this.#devices = (saved?.devices ?? []).map((device) => ({ ...device, keys: Keys.fromHash(device.tokenHash) }))
  }
  #save(next) {
    writePrivate(this.file, { version: 1, devices: next.map(({ keys, ...device }) => device) })
    this.#devices = next
  }
  /** What may be shown: never a token's hash. */
  get list() {
    return this.#devices.map(({ id, name, pairedAt, lastUsedAt }) => ({ id, name, pairedAt, lastUsedAt }))
  }
  get isFull() {
    return this.#devices.length >= MAX_DEVICES
  }
  /** Pairing the same device again replaces its token. */
  pair({ id, name, publicKey }) {
    const token = randomBytes(32).toString('hex')
    const tokenHash = sha256(token).toString('hex')
    const others = this.#devices.filter((device) => device.id !== id)
    if (others.length >= MAX_DEVICES) throw new Error('too many devices')
    const device = { id, name, publicKey, tokenHash, pairedAt: new Date().toISOString(), lastUsedAt: null, keys: Keys.fromHash(tokenHash) }
    this.#save([...others, device])
    return token
  }
  /** Whose key a header names. Every device is compared. */
  owner(keyID) {
    let match = null
    for (const device of this.#devices) if (equal(device.keys.id, keyID)) match = device
    return match
  }
  holds(device) {
    return this.#devices.some((one) => one.tokenHash === device.tokenHash)
  }
  /** Only for `yap server status`, so it is written once an hour at most. */
  noteUsed(device, now = new Date()) {
    if (device.lastUsedAt && now - new Date(device.lastUsedAt) < 3_600_000) return
    const next = this.#devices.map((one) => (one.id === device.id ? { ...one, lastUsedAt: now.toISOString() } : one))
    try {
      this.#save(next)
    } catch {}
  }
  revoke(ids) {
    const gone = this.#devices.filter((device) => ids.includes(device.id))
    if (gone.length > 0) this.#save(this.#devices.filter((device) => !ids.includes(device.id)))
    return gone.map(({ id, name }) => ({ id, name }))
  }
}

/** The devices `query` names: `all`, a whole name, or the beginning of an id. */
export function matching(devices, query) {
  if (query === '--all') return devices
  const wanted = query.toLowerCase()
  const named = devices.filter((device) => device.name.toLowerCase() === wanted)
  return named.length > 0 ? named : devices.filter((device) => wanted.length >= 4 && device.id.toLowerCase().startsWith(wanted))
}
