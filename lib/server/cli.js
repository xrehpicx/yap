// `yap server …`: a compute server for paired Yap devices, on Linux.

import path from 'node:path'
import { existsSync } from 'node:fs'
import { createInterface } from 'node:readline'
import { parseArgs } from 'node:util'
import { makeBackends } from './backends.js'
import { Compute } from './compute.js'
import { ConfigError, isInitialized, loadConfig, serverHome, writePrivate } from './config.js'
import { ask, pairWith, serveControl } from './control.js'
import { Gateway } from './gateway.js'
import { addresses, inContainer, pairLink } from './net.js'
import { PairingCode } from './pair.js'
import { qrText } from './qr.js'
import { ReplayWindow } from './seal.js'
import { DeviceStore, loadIdentity, matching } from './store.js'

export const SERVER_USAGE = `Usage: yap server <command>

Lets your own Linux machine transcribe and polish for your paired iPhone and Mac. It sits in front of
model servers you run (Whisper, Ollama, vLLM, llama.cpp), and keeps nothing: no audio, no text.

  init                   Save the settings, and make this server's key
      --name <name>          What your devices call it (default: this machine's name)
      --asr-url <url>        A speech server with /v1/audio/transcriptions
      --asr-model <id>
      --llm-url <url>        A language model server with /v1/chat/completions
      --llm-model <id>
      --diarize-url <url>    A speech server that answers in diarized_json (optional)
      --diarize-model <id>
      --port <n>             Default 48391
      --lan-host <host>      The address your devices use at home, when Yap cannot tell
      --tailscale-host <h>   The address they use away from home
      --force                Replace settings that are there. Paired devices stay paired.
  start                  Run it, in the foreground
  pair                   Show a QR code and a six-digit code, for five minutes, to pair one device
  status                 Is it running, can it reach its models, and which devices are paired
  revoke <device>|--all  Unpair a device, by name or by the start of its id

Settings can also come from the environment, which wins: YAP_ASR_BASE_URL, YAP_ASR_MODEL, YAP_ASR_API_KEY,
YAP_LLM_BASE_URL, YAP_LLM_MODEL, YAP_LLM_API_KEY, YAP_SERVER_NAME, YAP_SERVER_PORT, YAP_SERVER_LAN_HOST,
YAP_SERVER_TAILSCALE_HOST. Docker templates: docker/yap-server in the repository.`

/** Something to say on the terminal, without a stack trace. */
export class UsageError extends Error {}

/** One line of the server's log. Names and numbers only; nothing that was sent is ever handed to it. */
function log(event, fields = {}) {
  const text = Object.entries(fields).map(([name, value]) => `${name}=${typeof value === 'string' && /\s/.test(value) ? `"${value}"` : value}`)
  console.log([new Date().toISOString(), event, ...text].join(' '))
}

function options(args, names) {
  try {
    return parseArgs({ args, options: names, allowPositionals: true })
  } catch (error) {
    throw new UsageError(error.message)
  }
}

function init(args, home) {
  const text = { type: 'string' }
  const { values } = options(args, {
    name: text, port: text, 'lan-host': text, 'tailscale-host': text, 'asr-url': text, 'asr-model': text, 'llm-url': text,
    'llm-model': text, 'diarize-url': text, 'diarize-model': text, force: { type: 'boolean' },
  })
  if (isInitialized(home) && !values.force) throw new UsageError(`This server is set up already (${home}). Use --force to replace its settings.`)
  const backend = (url, model) => (url ? { url, model: model ?? '' } : undefined)
  const saved = {
    version: 1, name: values.name, port: values.port ? Number(values.port) : undefined, lanHost: values['lan-host'],
    tailscaleHost: values['tailscale-host'], asr: backend(values['asr-url'], values['asr-model']),
    llm: backend(values['llm-url'], values['llm-model']), diarize: backend(values['diarize-url'], values['diarize-model']),
  }
  // Checked before anything is written.
  const config = loadConfig({ home, saved })
  writePrivate(path.join(home, 'server.json'), saved)
  loadIdentity(home)
  console.log(`${config.name} is set up in ${home}`)
  console.log(`  Speech    ${config.asr ? `${config.asr.url} ${config.asr.model}` : 'none (set --asr-url)'}`)
  console.log(`  Language  ${config.llm ? `${config.llm.url} ${config.llm.model}` : 'none (set --llm-url)'}`)
  console.log('\nNext: `yap server start`, then `yap server pair` in another terminal.')
}

export async function start(home, { env = process.env, write = log } = {}) {
  const config = loadConfig({ home, env })
  if (!config.asr && !config.llm) {
    throw new UsageError('There is no model server to use. Set YAP_ASR_BASE_URL or YAP_LLM_BASE_URL, or run `yap server init`.')
  }
  const identity = loadIdentity(home)
  const devices = new DeviceStore(home)
  const backends = makeBackends(config)
  const compute = new Compute(config, backends, { log: write })
  const gateway = new Gateway({ config, identity, devices, compute, window: new ReplayWindow(), code: new PairingCode(), log: write })

  const status = async () => {
    const { lan, tailscale } = addresses(config)
    return {
      running: true, name: config.name, port: gateway.port, lan, tailscale, hardware: compute.hardware, devices: devices.list,
      asr: config.asr && { model: config.asr.model, url: config.asr.url, ready: await backends.asr.isReady() },
      llm: config.llm && { model: config.llm.model, url: config.llm.url, ready: await backends.llm.isReady() },
      jobs: compute.slots.used, streams: compute.streams.count,
    }
  }
  const startPairing = () => {
    if (devices.isFull) return null
    const { code, expiresAt } = gateway.code.begin()
    const where = { ...addresses(config), port: gateway.port, name: config.name }
    return { code, expiresAt, ...where, link: pairLink({ ...where, code, publicKey: identity.publicKey }) }
  }
  const closeControl = await serveControl(gateway, home, { status, startPairing })
  let port
  try {
    port = await gateway.listen()
  } catch (error) {
    closeControl()
    throw error.code === 'EADDRINUSE' ? new UsageError(`Port ${config.port} is in use. Set YAP_SERVER_PORT to another one.`) : error
  }
  write('listening', { port, name: config.name, speech: config.asr?.model || (config.asr ? 'yes' : 'none'), language: config.llm?.model || 'none', devices: devices.list.length })
  return {
    gateway, port,
    async stop() {
      closeControl()
      await gateway.close()
    },
  }
}

async function run(home) {
  const server = await start(home)
  await new Promise((resolve) => {
    for (const signal of ['SIGINT', 'SIGTERM']) process.once(signal, resolve)
  })
  await server.stop()
  log('stopped')
}

async function pair(home) {
  const input = createInterface({ input: process.stdin })
  let asked = null
  let ended = null
  let isPaired = false
  let isClosed = false
  // Without anybody there to answer, the answer is no.
  input.on('close', () => {
    isClosed = true
    asked?.reply({ answer: false, id: asked.id })
  })
  input.on('line', (line) => {
    if (!asked) return
    const { reply, id } = asked
    asked = null
    reply({ answer: /^\s*y(es)?\s*$/i.test(line), id })
  })
  const isRunning = await pairWith(home, (event, reply) => {
    if (event.event === 'code') {
      printCode(event)
    } else if (event.event === 'ask') {
      if (isClosed) return reply({ answer: false, id: event.id })
      asked = { reply, id: event.id }
      process.stdout.write(`\nDoes “${event.deviceName}” show ${event.matchCode}? [y/N] `)
    } else if (event.event === 'paired') {
      isPaired = true
      console.log(`\nPaired with ${event.deviceName}.`)
    } else if (event.event === 'ended') {
      ended = event.why
    }
  })
  input.close()
  process.stdin.unref?.()
  if (!isRunning) throw new UsageError('Yap Server is not running here. Start it with `yap server start`.')
  if (!isPaired) throw new UsageError(ended ?? 'Not paired.')
}

function printCode({ link, code, lan, tailscale, port, name }) {
  if (process.stdout.isTTY && (lan || tailscale)) console.log(`\n${qrText(link)}\n`)
  console.log(`Pair with ${name}`)
  if (lan || tailscale) console.log('  Point your iPhone’s camera at the code above, or open Yap and choose')
  else console.log('  Open Yap and choose')
  console.log('  Settings → Compute & Streaming → Add Linux Server, and type:\n')
  if (lan) console.log(`  Address    ${lan}:${port}`)
  if (tailscale) console.log(`  Tailscale  ${tailscale}:${port}`)
  if (!lan && !tailscale) {
    console.log(`  Address    this machine’s address, with port ${port}`)
    if (inContainer()) console.log('             (set YAP_SERVER_LAN_HOST to get a QR code)')
  }
  console.log(`  Code       ${code.slice(0, 3)} ${code.slice(3)}`)
  console.log('\nThe code works once, for five minutes. Keep this open.')
}

function printDevices(devices) {
  if (devices.length === 0) return console.log('\nNo device is paired. Run `yap server pair`.')
  console.log('\nPaired devices')
  for (const { id, name, lastUsedAt } of devices) {
    console.log(`  ${id.slice(0, 8)}  ${name}${lastUsedAt ? `  last used ${lastUsedAt.slice(0, 10)}` : ''}`)
  }
}

async function status(home) {
  const now = await ask(home, { command: 'status' })
  if (!now) {
    console.log('Yap Server is not running here. Start it with `yap server start`.')
    if (existsSync(path.join(home, 'devices.json'))) printDevices(new DeviceStore(home).list)
    process.exitCode = 1
    return
  }
  const model = (backend) => (backend ? `${backend.ready ? 'ready' : 'NOT answering'}  ${backend.model || backend.url}` : 'not set up')
  const rows = [
    ['Status', `running on port ${now.port}`], ['Name', now.name], ['Hardware', now.hardware],
    ['Address', now.lan ?? 'unknown (set YAP_SERVER_LAN_HOST)'], ['Tailscale', now.tailscale ?? 'none'],
    ['Speech', model(now.asr)], ['Language', model(now.llm)], ['Working on', `${now.jobs} jobs, ${now.streams} dictations`],
  ]
  for (const [label, value] of rows) console.log(`${label.padEnd(11)} ${value}`)
  printDevices(now.devices)
}

async function revoke(args, home) {
  const query = args.join(' ').trim()
  if (!query) throw new UsageError('usage: yap server revoke <device>|--all')
  const answer = await ask(home, { command: 'revoke', device: query }) ?? revokeOffline(query, home)
  if (answer.error) throw new UsageError(answer.error)
  if (answer.ambiguous) {
    printDevices(answer.ambiguous)
    throw new UsageError(`More than one device is called ${query}. Use the start of its id.`)
  }
  if (answer.revoked.length === 0) throw new UsageError(query === '--all' ? 'No device is paired.' : `No paired device is called ${query}.`)
  for (const { name } of answer.revoked) console.log(`Unpaired ${name}.`)
}

function revokeOffline(query, home) {
  const devices = new DeviceStore(home)
  const found = matching(devices.list, query)
  if (found.length > 1 && query !== '--all') return { ambiguous: found }
  return { revoked: devices.revoke(found.map((device) => device.id)) }
}

export async function serverCommand([command, ...args], { home = serverHome() } = {}) {
  const commands = {
    init: () => init(args, home), start: () => run(home), pair: () => pair(home), status: () => status(home), revoke: () => revoke(args, home),
  }
  if (command === undefined || ['help', '--help', '-h'].includes(command)) return console.log(SERVER_USAGE)
  if (!Object.hasOwn(commands, command)) throw new UsageError(`unknown server command "${command}".\n\n${SERVER_USAGE}`)
  try {
    await commands[command]()
  } catch (error) {
    if (error instanceof ConfigError) throw new UsageError(error.message)
    throw error
  }
}
