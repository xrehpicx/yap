// Which addresses a phone can reach this server at, and who may ask.

import { existsSync } from 'node:fs'
import { isIPv4, isIPv6 } from 'node:net'
import { networkInterfaces } from 'node:os'

const octets = (address) => address.split('.').map(Number)
const isPrivate = ([a, b]) =>
  a === 10 || a === 127 || (a === 192 && b === 168) || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31)
/** 100.64.0.0/10, the range Tailscale hands out. */
const isTailscale = ([a, b]) => a === 100 && b >= 64 && b <= 127

/** On this machine, the local network or the tailnet. It says who may ask; the pairing says who is answered. */
export function isLocalPeer(address) {
  if (!address) return false
  const bare = address.replace(/%.*$/, '').toLowerCase()
  const mapped = bare.startsWith('::ffff:') ? bare.slice(7) : bare
  if (isIPv4(mapped)) return isPrivate(octets(mapped)) || isTailscale(octets(mapped))
  if (!isIPv6(bare)) return false
  return bare === '::1' || /^fe[89ab]/.test(bare) || /^f[cd]/.test(bare)
}

export const inContainer = () => existsSync('/.dockerenv') || existsSync('/run/.containerenv')

const VIRTUAL = /^(lo|docker|br-|veth|virbr|cni|flannel|podman|vmnet|utun|tun|wg|zt)/

/** Inside a container its own addresses reach nobody, so there only what was set counts. */
export function addresses(config, { interfaces = networkInterfaces(), container = inContainer() } = {}) {
  const found = container ? [] : Object.entries(interfaces).flatMap(([name, list]) =>
    (list ?? []).filter((entry) => entry.family === 'IPv4' && !entry.internal).map((entry) => ({ name, address: entry.address })))
  const lan = found.find(({ name, address }) =>
    !VIRTUAL.test(name) && isPrivate(octets(address)) && !address.startsWith('169.254.'))
  const tailscale = found.find(({ address }) => isTailscale(octets(address)))
  return { lan: config.lanHost ?? lan?.address ?? null, tailscale: config.tailscaleHost ?? tailscale?.address ?? null }
}

/** What the QR code holds. Everything in it is also printed, for typing. */
export function pairLink({ name, code, port, publicKey, lan, tailscale }) {
  const query = new URLSearchParams()
  if (lan) query.set('h', lan)
  if (tailscale) query.set('ts', tailscale)
  query.set('p', String(port))
  query.set('c', code)
  query.set('k', publicKey.toString('base64url'))
  query.set('n', name)
  return `yap://pair-server?${query.toString().replaceAll('+', '%20')}`
}
