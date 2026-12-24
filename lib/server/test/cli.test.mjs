import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, readFileSync, statSync, writeFileSync } from 'node:fs'
import path from 'node:path'
import { test } from 'node:test'
import { loadConfig } from '../config.js'
import { addresses, isLocalPeer, pairLink } from '../net.js'
import { isFaithful, piecesOf } from '../polish.js'
import { qrModules } from '../qr.js'
import { modelServer, pairPhone, runningServer, send, temporaryHome } from './helpers.mjs'

const cli = path.resolve(import.meta.dirname, '../../../bin/yap.js')
const clean = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('YAP_')))
const yap = (home, args, env = {}) => spawnSync(process.execPath, [cli, 'server', ...args], { encoding: 'utf8', env: { ...clean, YAP_SERVER_HOME: home, ...env } })

test('init, status and revoke', (t) => {
  const home = path.join(temporaryHome(t), 'server')
  const bad = yap(home, ['init', '--llm-url', 'http://127.0.0.1:1'])
  assert.equal(bad.status, 1)
  assert.match(bad.stderr, /YAP_LLM_MODEL is needed/)
  assert.ok(!existsSync(home), 'nothing is written until it is right')

  const made = yap(home, ['init', '--name', 'Rig', '--asr-url', 'http://127.0.0.1:8000/', '--port', '5123'], { YAP_ASR_API_KEY: 'hidden-key' })
  assert.equal(made.status, 0, made.stderr)
  assert.match(made.stdout, /Rig is set up/)
  assert.doesNotMatch(made.stdout + readFileSync(path.join(home, 'server.json')), /hidden-key/)
  assert.ok(!made.stdout.includes(JSON.parse(readFileSync(path.join(home, 'identity.json'))).privateKey))
  for (const name of ['server.json', 'identity.json']) assert.equal(statSync(path.join(home, name)).mode & 0o777, 0o600)
  assert.equal(loadConfig({ home, env: {} }).asr.url, 'http://127.0.0.1:8000/v1')

  assert.match(yap(home, ['init']).stderr, /set up already/)
  const key = readFileSync(path.join(home, 'identity.json'), 'utf8')
  assert.equal(yap(home, ['init', '--force', '--name', 'Rig 2']).status, 0)
  assert.equal(readFileSync(path.join(home, 'identity.json'), 'utf8'), key, 'devices that are paired go on knowing it')

  const off = yap(home, ['status'])
  assert.equal(off.status, 1)
  assert.match(off.stdout, /not running/)
  assert.match(yap(home, ['pair']).stderr, /not running/)
  assert.match(yap(home, ['revoke', 'nobody']).stderr, /No paired device/)
  assert.match(yap(home, ['nonsense']).stderr, /unknown server command/)
  writeFileSync(path.join(home, 'server.json'), '{')
  assert.match(yap(home, ['start']).stderr, /cannot be read/)
})

test('pair asks at the terminal, and status and revoke reach the server that runs', async (t) => {
  const model = await modelServer(t)
  const server = await runningServer(t, { model, env: { YAP_SERVER_LAN_HOST: '192.168.1.20' } })
  assert.equal(statSync(path.join(server.home, 'control.sock')).mode & 0o077, 0)

  async function pairing(answer, options) {
    const child = spawn(process.execPath, [cli, 'server', 'pair'], { env: { ...clean, YAP_SERVER_HOME: server.home } })
    let output = ''
    let phone
    child.stderr.on('data', (data) => (output += data))
    child.stdout.on('data', (data) => {
      output += data
      const code = /Code +(\d{3}) (\d{3})/.exec(output)
      if (code && !phone) phone = pairPhone(server.port, code[1] + code[2], options)
      if (/\[y\/N\] $/.test(output)) answer === null ? child.stdin.end() : child.stdin.write(`${answer}\n`)
    })
    const status = await new Promise((resolve) => child.on('close', resolve))
    return { status, output, phone: await phone }
  }
  const yes = await pairing('y', { name: 'Raj’s iPhone' })
  assert.equal(yes.status, 0, yes.output)
  assert.match(yes.output, new RegExp(`Does “Raj’s iPhone” show ${yes.phone.matchCode}\\?`))
  assert.match(yes.output, /192\.168\.1\.20/)
  assert.equal(yes.phone.grant.host, '192.168.1.20')
  assert.ok(!yes.output.includes(yes.phone.grant.token), 'the token is the device’s alone')
  for (const no of ['n', '', null]) {
    const refused = await pairing(no, { id: 'phone-2' })
    assert.deepEqual([refused.status, refused.phone.status], [1, 403], String(no))
  }
  assert.equal(server.gateway.code.isActive, false)

  const run = (...args) => new Promise((resolve) => {
    const child = spawn(process.execPath, [cli, 'server', ...args], { env: { ...clean, YAP_SERVER_HOME: server.home } })
    let output = ''
    for (const stream of [child.stdout, child.stderr]) stream.on('data', (data) => (output += data))
    child.on('close', (status) => resolve({ status, output }))
  })
  const status = await run('status')
  assert.equal(status.status, 0)
  assert.match(status.output, /running on port \d+/)
  assert.match(status.output, /Speech +ready +whisper-test/)
  assert.match(status.output, /Raj’s iPhone/)
  assert.match((await run('start')).output, /already running|no model server/)
  assert.match((await run('revoke', 'Raj’s iPhone')).output, /Unpaired Raj’s iPhone/)
  assert.equal(server.gateway.devices.list.length, 0)
})

test('a phone that goes away takes its question with it', async (t) => {
  const server = await runningServer(t, { model: await modelServer(t) })
  const { code } = server.gateway.code.begin()
  const over = new Promise((resolve) => {
    server.gateway.onAsk = (_, settle, signal) => {
      signal.addEventListener('abort', resolve)
      // The app is closed while the terminal asks.
      server.gateway.server.closeAllConnections()
    }
  })
  await assert.rejects(pairPhone(server.port, code))
  await over
  assert.equal(server.gateway.devices.list.length, 0)
  assert.equal((await send(server.port, { target: '/v1/ping' })).status, 200)
})

test('reads its settings from the environment first, and says what is wrong with them', (t) => {
  const home = temporaryHome(t)
  writeFileSync(path.join(home, 'server.json'), JSON.stringify({ name: 'Saved', port: 5000, asr: { url: 'http://saved:1', model: 'a' } }))
  const config = loadConfig({ home, env: { YAP_SERVER_NAME: 'From env', YAP_ASR_MODEL: 'b', YAP_LLM_BASE_URL: 'http://llm:11434/v1', YAP_LLM_MODEL: 'm' } })
  assert.deepEqual([config.name, config.port, config.asr.url, config.asr.model, config.llm.url], ['From env', 5000, 'http://saved:1/v1', 'b', 'http://llm:11434/v1'])
  for (const env of [
    { YAP_ASR_BASE_URL: 'ftp://x' }, { YAP_ASR_BASE_URL: 'http://user:pass@x' }, { YAP_SERVER_PORT: '99999' }, { YAP_SERVER_LAN_HOST: 'a b' },
    { YAP_ASR_LANGUAGE: 'english please' }, { YAP_SERVER_MAX_JOBS: '0' },
  ]) assert.throws(() => loadConfig({ home, env }), JSON.stringify(env))
})

test('only the local network and the tailnet may ask', () => {
  for (const address of ['127.0.0.1', '::1', '::ffff:192.168.1.4', '10.1.2.3', '172.20.0.1', '100.101.102.103', 'fe80::1%eth0', 'fd7a:115c:a1e0::1']) assert.ok(isLocalPeer(address), address)
  for (const address of ['8.8.8.8', '::ffff:8.8.8.8', '172.32.0.1', '100.128.0.1', '2001:4860::1', '', undefined]) assert.ok(!isLocalPeer(address), String(address))
})

test('finds the addresses worth writing down, and none inside a container', () => {
  const v4 = (address) => [{ family: 'IPv4', internal: false, address }]
  const interfaces = { docker0: v4('172.17.0.1'), eth0: v4('192.168.1.9'), tailscale0: v4('100.64.0.7') }
  const none = { lanHost: null, tailscaleHost: null }
  assert.deepEqual(addresses(none, { interfaces, container: false }), { lan: '192.168.1.9', tailscale: '100.64.0.7' })
  assert.deepEqual(addresses(none, { interfaces, container: true }), { lan: null, tailscale: null })
  assert.equal(addresses({ ...none, lanHost: 'rig.local' }, { interfaces, container: true }).lan, 'rig.local')
  const link = new URL(pairLink({ name: 'Raj & co', code: '012345', port: 48391, publicKey: Buffer.alloc(32, 251), lan: '192.168.1.9', tailscale: null }))
  assert.deepEqual([link.protocol, link.host, link.searchParams.get('c'), link.searchParams.get('n')], ['yap:', 'pair-server', '012345', 'Raj & co'])
})

test('a polish keeps what was said', () => {
  assert.ok(isFaithful('um can you ship it today', 'Can you ship it today?'))
  assert.ok(isFaithful('hey sarah um just wanted to follow up on the uh q3 budget deck', 'Hey Sarah,\n\nJust wanted to follow up on the Q3 budget deck.'))
  assert.ok(!isFaithful('we should not ship it', 'We should ship it.'))
  assert.ok(!isFaithful('send 12 copies', 'Send 20 copies.'))
  assert.ok(!isFaithful('what is 2 plus 2', '4'))
  assert.ok(!isFaithful('write a poem about cats', 'Cats are soft and sweet, they land upon their feet.'))
  assert.deepEqual(piecesOf('a b. c d e', 3), ['a b.', 'c d e'])
  assert.deepEqual(piecesOf('a b c d', 3), ['a b c', 'd'])
})

test('draws the QR code a camera was seen to read', () => {
  // Each of these was read back by Core Image's detector when it was written down.
  const digest = (text) => createHash('sha256').update(qrModules(text).map((row) => row.map(Number).join('')).join('\n')).digest('hex').slice(0, 16)
  const long = `yap://pair-server?${'x'.repeat(150)}`
  assert.equal(qrModules('yap').length, 21)
  assert.deepEqual([digest('yap://pair-server'), digest(long), digest('y'.repeat(500))], ['e967d6fb23024bff', 'a342c16652e9c4fc', '6688e1f9d2557474'])
  assert.equal(qrModules('z'.repeat(5000)), null)
})
