// Where Yap Server keeps its few files, and what it is set to. Every setting can also come from the
// environment, which wins: that is how the Docker templates set them.
//
//   server.json    name, port, addresses, backends (may hold a backend's API key)
//   identity.json  this server's lasting key
//   devices.json   paired devices; a token's hash is what its messages are sealed with
//
// All of them are for this user alone (0600, in a 0700 folder). No audio and no text is ever among them.

import { chmodSync, closeSync, existsSync, fsyncSync, mkdirSync, openSync, readFileSync, renameSync, rmSync, writeSync } from 'node:fs'
import { homedir, hostname } from 'node:os'
import path from 'node:path'
import { randomBytes } from 'node:crypto'
import { clean } from './text.js'

export const DEFAULT_PORT = 48391

export function serverHome(env = process.env) {
  if (env.YAP_SERVER_HOME) return path.resolve(env.YAP_SERVER_HOME)
  return path.join(env.XDG_CONFIG_HOME || path.join(homedir(), '.config'), 'yap', 'server')
}

/** Null when there is no such file. One that is there and cannot be read is an error, never "nothing". */
export function readPrivate(file) {
  if (!existsSync(file)) return null
  try {
    // Written by hand, or copied: closed to everybody else before it is used.
    chmodSync(file, 0o600)
  } catch {}
  return JSON.parse(readFileSync(file, 'utf8'))
}

/** Whole, or not at all. */
export function writePrivate(file, value) {
  mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 })
  const temporary = `${file}.${randomBytes(6).toString('hex')}.tmp`
  const handle = openSync(temporary, 'wx', 0o600)
  try {
    writeSync(handle, JSON.stringify(value, null, 2) + '\n')
    fsyncSync(handle)
  } catch (error) {
    closeSync(handle)
    rmSync(temporary, { force: true })
    throw error
  }
  closeSync(handle)
  renameSync(temporary, file)
}

/** What is wrong with a setting, in words for the terminal. */
export class ConfigError extends Error {}

function baseURL(value, name) {
  if (!value) return null
  let url
  try {
    url = new URL(value)
  } catch {
    throw new ConfigError(`${name} is not a URL: ${value}`)
  }
  if (!['http:', 'https:'].includes(url.protocol)) throw new ConfigError(`${name} must start with http:// or https://`)
  if (url.username || url.password) throw new ConfigError(`${name} must not hold a password. Use the API key setting.`)
  // `http://host:8000` and `http://host:8000/v1/` are the same server.
  const trimmed = url.href.replace(/[?#].*$/, '').replace(/\/+$/, '')
  return /\/v\d+$/.test(trimmed) ? trimmed : `${trimmed}/v1`
}

function port(value, name) {
  const number = Number(value)
  if (!Number.isInteger(number) || number < 0 || number > 65535) throw new ConfigError(`${name} must be a port number`)
  return number
}

function count(value, name, most) {
  const number = Number(value)
  if (!Number.isInteger(number) || number < 1 || number > most) throw new ConfigError(`${name} must be from 1 to ${most}`)
  return number
}

function host(value, name) {
  if (!value) return null
  if (!/^[A-Za-z0-9._:-]{1,253}$/.test(value)) throw new ConfigError(`${name} must be a host name or an address, without a port`)
  return value
}

function backend(saved, env, prefix) {
  const url = baseURL(env[`${prefix}_BASE_URL`] ?? saved?.url, `${prefix}_BASE_URL`)
  if (!url) return null
  return { url, model: env[`${prefix}_MODEL`] || saved?.model || '', apiKey: env[`${prefix}_API_KEY`] || saved?.apiKey || '' }
}

function savedConfig(home) {
  const file = path.join(home, 'server.json')
  try {
    return readPrivate(file) ?? {}
  } catch {
    throw new ConfigError(`${file} cannot be read. Fix it, or run \`yap server init --force\`.`)
  }
}

/** The saved settings with the environment over them. */
export function loadConfig({ home = serverHome(), env = process.env, saved = savedConfig(home) } = {}) {
  const config = {
    home,
    name: clean(env.YAP_SERVER_NAME || saved.name || hostname().replace(/\.local$/, ''), 64) || 'Yap Server',
    bind: env.YAP_SERVER_BIND || saved.bind || '0.0.0.0',
    port: port(env.YAP_SERVER_PORT || saved.port || DEFAULT_PORT, 'port'),
    lanHost: host(env.YAP_SERVER_LAN_HOST || saved.lanHost, 'YAP_SERVER_LAN_HOST'),
    tailscaleHost: host(env.YAP_SERVER_TAILSCALE_HOST || saved.tailscaleHost, 'YAP_SERVER_TAILSCALE_HOST'),
    hardware: clean(env.YAP_SERVER_HARDWARE || saved.hardware || '', 64),
    language: env.YAP_ASR_LANGUAGE || saved.language || '',
    maxJobs: count(env.YAP_SERVER_MAX_JOBS || saved.maxJobs || 2, 'YAP_SERVER_MAX_JOBS', 32),
    asr: backend(saved.asr, env, 'YAP_ASR'),
    llm: backend(saved.llm, env, 'YAP_LLM'),
    diarize: backend(saved.diarize, env, 'YAP_DIARIZE'),
  }
  if (config.language && !/^[a-z]{2,3}$/.test(config.language)) throw new ConfigError('YAP_ASR_LANGUAGE must be a code like en')
  if (config.llm && !config.llm.model) throw new ConfigError('YAP_LLM_MODEL is needed with YAP_LLM_BASE_URL')
  return config
}

export const isInitialized = (home) => existsSync(path.join(home, 'server.json'))
