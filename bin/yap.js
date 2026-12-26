#!/usr/bin/env node
import { spawn, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { homedir, userInfo } from 'node:os'
import path from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'
import { sourceHash } from '../scripts/source-hash.mjs'

const root = path.resolve(import.meta.dirname, '..')
const homeDir = process.env.YAP_HOME_DIR && path.isAbsolute(process.env.YAP_HOME_DIR)
  ? process.env.YAP_HOME_DIR
  : homedir()
const support = path.join(homeDir, 'Library', 'Application Support', 'yap')
const app = process.env.YAP_APP_PATH ?? '/Applications/Yap.app'
const helper = process.env.YAP_HELPER_PATH ?? path.join(app, 'Contents', 'MacOS', 'Yap')
const buildInfoPath = path.join(support, 'build.json')

const BUNDLE_ID = 'com.yap-dictate.app'
const configPath = path.join(homeDir, '.config', 'yap', 'config.json')
const statePath = path.join(support, 'state.json')
const historyPath = path.join(support, 'history.jsonl')
const logPath = path.join(homeDir, 'Library', 'Logs', 'yap', 'yap.log')
const agentPath = path.join(homeDir, 'Library', 'LaunchAgents', `${BUNDLE_ID}.plist`)

const MAX_HOTKEYS = 5
const DEFAULTS = {
  hotkey: 'fn',
  extraHotkeys: [],
  paused: false,
  mode: 'hold',
  model: 'fluid-speech-pro',
  paste: 'auto',
  format: true,
  localPolish: true,
  localLLMModel: 'auto',
  enableITN: true,
  restoreClipboard: true,
  trailingSpace: true,
  sounds: true,
  soundPack: 'classic',
  hud: true,
  history: true,
  sendApps: [],
  screenContext: true,
  learnFromEdits: true,
  checkForUpdates: true,
  autoUpdate: false,
  vocabulary: [],
  debug: false,
  replacements: {},
  voiceCommandsEnabled: true,
  voiceCommands: [
    { id: 'default-send-message', phrase: 'send message', action: 'return', enabled: true },
    { id: 'default-submit-message', phrase: 'submit message', action: 'cmd_return', enabled: true },
  ],
  meetingCaptureMode: 'dual-channel',
  meetingLanguage: 'auto',
  meetingASRModel: 'fluid-speech-pro',
  meetingDiarizer: 'nemotron3-rolling',
  meetingEmotionHeatmap: false,
  meetingDenoiseBeforeTranscribe: false,
  meetingSpeakerEmbedder: 'auto',
  meetingExcludeDictation: true,
  meetingHotkey: 'double:right_option',
  readClipboardHotkey: 'right_option',
  ambientEnabled: false,
  ambientDeferOnBatteryThermal: true,
  ambientExcludedApps: [],
  meetingStorageBudgetGB: 2.0,
  meetingAudioRetentionDays: 0,
  hooksEnabled: true,
  allowedAgentURLSchemes: [],
  ttsEngine: 'phonon',
  caramelAutomaticDelivery: true,
  ttsEmotion: '',
  ttsSpeaker: '',
  ttsLanguage: '',
}
const CHOICES = {
  mode: ['hold', 'toggle'],
  paste: ['auto', 'always', 'clipboard'],
  soundPack: [
    'classic', 'shutter', 'walnut', 'detent', 'transport', 'frost-tap', 'felt-halo', 'ceramic', 'brass',
    'ribbon', 'typewriter', 'marimba', 'pencil', 'droplet', 'singing-bowl', 'split-flap', 'pixel',
  ],
  meetingCaptureMode: ['dual-channel', 'single-mic'],
  meetingLanguage: ['auto', 'en', 'multilingual'],
  meetingASRModel: ['fluid-speech-pro', 'parakeet-v2', 'parakeet-v3', 'parakeet-ultra', 'nemotron-lite', 'mlx-qwen3-asr'],
  meetingDiarizer: ['nemotron3-rolling', 'nemotron3-offline', 'pyannote-vbx', 'sortformer-offline', 'lseend'],
  meetingSpeakerEmbedder: ['auto', 'campplus', 'wespeaker'],
  ttsEngine: ['phonon', 'caramel', 'neutts', 'supertonic3', 'chatterbox'],
  ttsEmotion: ['', 'neutral', 'happy', 'sad', 'angry', 'surprised', 'fearful', 'disgusted'],
}

const USAGE = `yap — hold a key, talk, and the text lands where you are typing. Fully local.

Usage: yap <command>

  start                    Start dictation in the background
  stop                     Stop it
  restart                  Restart it (picks up config changes)
  status                   Show whether it is running and which permissions it has
  on | off                 Switch dictation on or off without quitting (the menu bar switch)
  doctor                   Check the whole setup and say what to fix
  install                  Start automatically at login
  uninstall                Stop starting at login

  hotkey [keys]            Show the dictation hotkeys, or set the main one, e.g. fn, right_option, ctrl+opt+space
  hotkey add|remove <keys> Add or remove another hotkey that also starts a dictation (up to ${MAX_HOTKEYS} in all)
  send                     List apps where Yap presses Return after pasting
  send add|remove <app>    Turn that on or off for an app, e.g. yap send add Slack
  send all|off             Turn it on for every app, or off everywhere
  model [id]               List speech models, or switch to one (canary-1b-v2, lfm3-audio-2b are experimental)
  config                   Print the config and where it lives
  config set <key> <value>
  config unset <key>

  transcribe <file>        Use your dictation model and vocabulary (--json, --model <id>, --runs <n>)
                           --vocab adds comma-separated hints. --raw skips automatic personalization and polish.
                           canary-1b-v2: --lang <code>, --translate-to <code> (en <-> 25 European languages)
  speak [text]             Read text aloud locally (stdin when no text; --tts-engine, --emotion, --speaker,
                           --lang, --output <file.wav>, --no-play, --json; --engines lists them)
  server <subcommand>      Let this Linux machine transcribe and polish for your paired devices
                           (init | start | pair | status | revoke; yap server help)
  ambient search <terms>   Search saved Ambient speech (yap ambient search --help)
  journal <subcommand>     Read-only structured journal tools (day | search | meetings | meeting | ambient | people | loops | notes | photos | dictations | chats)
  meeting <subcommand>     Record, list, show, rename, recover, or diarize long meetings
                           (start | stop | status | list | show <id> | transcribe <file> | rename | recover | panel)
  makima <subcommand>        Manage hands-free commands and dry-run a spoken sentence (yap makima help)
  hook <subcommand>        Run local commands when meetings and dictations happen (approved in Yap)
                           (list | add | remove | enable | disable | on | off | test | logs)
  loops [list|complete|reopen|dismiss <id>]
                           List the open loops Yap heard you commit to, or check one off
  speakers <subcommand>    Sort out who is who in saved transcripts (yap speakers help)
                           (pending | queue | show | samples | assign | merge | skip | undo)
  sync <subcommand>        See what other devices changed on this Mac, and keep or revert it (yap sync help)
                           (history | show | keep | revert)
  skill <subcommand>       Install or inspect the Yap SKILL.md across detected coding agents
                           (status | install [--agent <id>] [--force] | uninstall [--agent <id>])
  download [model]         Download a model ahead of time
  history [n]              Show the last n dictations (default 10)
  send-time                Show how long you take from starting a dictation to sending it (--json, --reset)
  logs [-f]                Show the log
  run                      Run in the foreground (permissions then belong to your terminal)
`

// ---------------------------------------------------------------- helpers

function die(message) {
  console.error(`yap: ${message}`)
  process.exit(1)
}

const OFFICIAL_TEAM_ID = 'R9QFK9NM3Y'

function compareSemVer(a, b) {
  const pa = String(a ?? '').replace(/^v/i, '').split('-')[0].split('.').map(Number)
  const pb = String(b ?? '').replace(/^v/i, '').split('-')[0].split('.').map(Number)
  for (let i = 0; i < 3; i++) {
    const da = pa[i] || 0
    const db = pb[i] || 0
    if (da !== db) return da - db
  }
  return 0
}

function installedAppInfo() {
  if (!existsSync(helper)) return null
  const sig = spawnSync('codesign', ['-dvv', app], { encoding: 'utf8' }).stderr ?? ''
  const team = sig.match(/^TeamIdentifier=(.+)$/m)?.[1]?.trim() ?? null
  const plist = spawnSync('defaults', ['read', path.join(app, 'Contents', 'Info'), 'CFBundleShortVersionString'], {
    encoding: 'utf8',
  })
  const version = plist.status === 0 ? plist.stdout.trim() : null
  return { team, version }
}

function isOfficialInstall() {
  const info = installedAppInfo()
  if (!info || info.team !== OFFICIAL_TEAM_ID) return false
  const pkgVersion = readJSON(path.join(root, 'package.json'), {}).version
  if (!pkgVersion || !info.version) return true
  return compareSemVer(info.version, pkgVersion) >= 0
}

function isCurrent() {
  if (!existsSync(helper)) return false
  if (isOfficialInstall()) return true
  const receipt = readJSON(buildInfoPath, {})
  return receipt.source === sourceHash() && path.resolve(receipt.appPath ?? '') === path.resolve(app)
}

/**
 * Makes sure Yap.app is built from the installed source: on first use, and again after an
 * update. Never overwrites an official signed DMG install. Returns true when it had to build.
 */
function requireHelper() {
  if (process.platform !== 'darwin' || process.arch !== 'arm64') die('only macOS on Apple Silicon is supported.')
  if (isCurrent()) return false
  const info = installedAppInfo()
  if (info?.team === OFFICIAL_TEAM_ID) {
    // Official signed DMG exists, even if older than the npm CLI; never overwrite it with an ad-hoc build.
    return false
  }
  console.error(
    existsSync(helper)
      ? 'yap: Yap was updated; rebuilding the app…'
      : 'yap: building the Yap app. This takes a few minutes the first time.',
  )
  const build = spawnSync(process.execPath, [path.join(root, 'scripts', 'build-native.mjs'), '--install'], {
    stdio: 'inherit',
  })
  if (build.error || build.status !== 0) die('the build failed. The output above says why.')
  return true
}

function readJSON(file, fallback) {
  try {
    return JSON.parse(readFileSync(file, 'utf8'))
  } catch {
    return fallback
  }
}

function readConfig() {
  return readJSON(configPath, {})
}

function writeConfig(config) {
  mkdirSync(path.dirname(configPath), { recursive: true })
  writeFileSync(configPath, JSON.stringify(config, null, 2) + '\n')
}

/**
 * Runs a helper subcommand that prints JSON on stdout. Progress goes to the terminal via stderr.
 * Pass `stdin: 'inherit'` for commands that read piped JSON (e.g. `meeting panel upsert --stdin`).
 */
function helperJSON(args, { quiet = false, stdin = 'ignore' } = {}) {
  requireHelper()
  const result = spawnSync(helper, args, {
    encoding: 'utf8',
    stdio: [stdin, 'pipe', quiet ? 'pipe' : 'inherit'],
    maxBuffer: 64 * 1024 * 1024,
  })
  if (result.error) die(result.error.message)
  if (result.status !== 0) {
    if (quiet && result.stderr) console.error(result.stderr.trim().replace(/^yap-helper:/gm, 'yap:'))
    process.exit(result.status ?? 1)
  }
  return JSON.parse(result.stdout)
}

/**
 * Hands a whole command to the helper: its arguments, its output and its exit code are the command's
 * own. stdin stays the terminal's, which is how the helper tells a person from a script.
 */
function forward(command, args) {
  requireHelper()
  const result = spawnSync(helper, [command, ...args], {
    encoding: 'utf8',
    stdio: ['inherit', 'inherit', 'pipe'],
    maxBuffer: 64 * 1024 * 1024,
  })
  if (result.stderr) process.stderr.write(result.stderr.replace(/^yap-helper:/gm, 'yap:'))
  if (result.error) die(result.error.message)
  // Set rather than called, so that nothing still being written to a pipe is lost.
  process.exitCode = result.status ?? 1
}

/** PIDs of the background daemon owned by the current user (no args, `daemon`, or `--background`). */
function daemonPids() {
  const uid = userInfo().uid
  const pids = new Set()

  // Prefer the live PID recorded in state.json after verifying it is still Yap owned by this user.
  const statePid = Number(readJSON(statePath, {}).pid)
  if (Number.isInteger(statePid) && statePid > 1) {
    try {
      process.kill(statePid, 0)
      const ps = spawnSync('ps', ['-p', String(statePid), '-o', 'uid=,command='], { encoding: 'utf8' })
      const line = (ps.stdout ?? '').trim()
      if (line.startsWith(`${uid} `) && /Yap\.app\/Contents\/MacOS\/Yap(?: daemon| --background)?$/.test(line)) {
        pids.add(statePid)
      }
    } catch {}
  }

  const result = spawnSync('pgrep', ['-u', String(uid), '-f', 'Yap\\.app/Contents/MacOS/Yap( daemon| --background)?$'], {
    encoding: 'utf8',
  })
  for (const raw of (result.stdout ?? '').split('\n')) {
    const pid = Number(raw.trim())
    if (Number.isInteger(pid) && pid > 1) pids.add(pid)
  }
  return [...pids]
}

async function waitFor(condition, timeoutMs) {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    if (condition()) return true
    await sleep(100)
  }
  return condition()
}

// ---------------------------------------------------------------- daemon

async function start() {
  const rebuilt = requireHelper()
  if (daemonPids().length > 0) {
    if (!rebuilt) {
      console.log('Yap is already running.')
      return printStatus()
    }
    await stop({ quiet: true })
  }
  rmSync(statePath, { force: true })
  // `open` launches through LaunchServices, so macOS attributes the Microphone and
  // Accessibility permissions to Yap itself rather than to this terminal. Right after a stop,
  // LaunchServices can still consider the old instance alive and refuse (error -600), so retry.
  for (let attempt = 1; ; attempt++) {
    const opened = spawnSync('open', ['-g', app, '--args', '--background'], { encoding: 'utf8' })
    if (opened.status === 0) break
    if (attempt === 10) die(`could not launch Yap: ${opened.stderr.trim()}`)
    await sleep(300)
  }
  if (!(await waitFor(() => existsSync(statePath), 8000))) {
    die(`Yap did not start. See ${logPath}`)
  }
  await sleep(300)
  printStatus()
}

async function stop({ quiet = false } = {}) {
  const pids = daemonPids()
  if (pids.length === 0) {
    if (!quiet) console.log('Yap is not running.')
    return true
  }
  for (const pid of pids) {
    try {
      process.kill(pid, 'SIGTERM')
    } catch {}
  }
  const stopped = await waitFor(() => daemonPids().length === 0, 5000)
  if (!stopped) {
    die('Yap did not stop within 5 seconds. Try quitting it from the menu bar.')
  }
  if (!quiet) console.log('Stopped Yap.')
  return true
}

async function reloadOrRestartIfRunning() {
  const pids = daemonPids()
  if (pids.length === 0) return
  // Live-reload config via SIGHUP so edits never interrupt an active dictation.
  for (const pid of pids) {
    try {
      process.kill(pid, 'SIGHUP')
    } catch {}
  }
  await sleep(150)
}

function printStatus() {
  const pids = daemonPids()
  if (pids.length === 0) {
    console.log('Yap is not running. Start it with `yap start`.')
    return false
  }
  const state = readJSON(statePath, {})
  const config = { ...DEFAULTS, ...readConfig() }
  const rows = [
    ['Status', `${state.paused ? 'off' : (state.phase ?? 'starting')} (pid ${pids[0]})`],
    ['Hotkey', `${config.mode === 'hold' ? 'hold' : 'press'} ${hotkeysOf(state, config).join(' or ')}${state.paused ? ' (off)' : ''}`],
    ['Model', `${state.model ?? config.model}${state.modelReady ? '' : ' (not ready yet)'}`],
    ['Accessibility', state.accessibility ? 'granted' : 'NOT granted'],
    ['Microphone', state.microphone ?? 'unknown'],
  ]
  for (const [label, value] of rows) console.log(`${label.padEnd(14)} ${value}`)

  if (state.paused) {
    console.log('\nYap is switched off, so the hotkey works as usual. Switch it on from the menu bar or with `yap on`.')
  }
  const settings = 'System Settings → Privacy & Security'
  if (!state.accessibility) {
    console.log(`\nThe hotkey and pasting need Accessibility. Enable "Yap" under ${settings} → Accessibility.`)
  }
  if (state.microphone === 'denied') {
    console.log(`\nMicrophone access was denied. Enable "Yap" under ${settings} → Microphone.`)
  }
  if (state.error) console.log(`\nLast error: ${state.error}`)
  return true
}

/** `yap on` and `yap off`: the same switch as the menu bar's, without quitting Yap. */
async function setSwitch(on) {
  const pids = daemonPids()
  if (pids.length === 0) {
    const config = readConfig()
    if (on) delete config.paused
    else config.paused = true
    writeConfig(config)
    console.log(`Yap is not running. It will start switched ${on ? 'on' : 'off'}; run \`yap start\`.`)
    return
  }
  process.kill(pids[0], on ? 'SIGUSR2' : 'SIGUSR1')
  await waitFor(() => readJSON(statePath, {}).paused === !on, 2000)
  printStatus()
}

function run() {
  requireHelper()
  if (daemonPids().length > 0) die('Yap is already running in the background. Run `yap stop` first.')
  const child = spawn(helper, [], { stdio: 'inherit' })
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => child.kill(signal))
  child.on('exit', (code) => process.exit(code ?? 0))
}

// ---------------------------------------------------------------- login item

function removeLegacyLaunchAgent() {
  if (!existsSync(agentPath)) return
  spawnSync('launchctl', ['bootout', `gui/${userInfo().uid}/${BUNDLE_ID}`], { stdio: 'ignore' })
  rmSync(agentPath, { force: true })
}

function install() {
  requireHelper()
  removeLegacyLaunchAgent()
  const result = helperJSON(['login-item', 'on'], { quiet: true })
  console.log(
    result.enabled
      ? 'Yap will now start at login.'
      : `Login item registered (${result.status}). Approve Yap in System Settings → General → Login Items if prompted.`,
  )
}

function uninstall() {
  removeLegacyLaunchAgent()
  if (existsSync(helper)) {
    helperJSON(['login-item', 'off'], { quiet: true })
  }
  console.log('Yap will no longer start at login. It keeps running until you `yap stop`.')
}

// ---------------------------------------------------------------- config

function parseValue(key, raw) {
  if (!(key in DEFAULTS)) die(`unknown config key "${key}". Keys: ${Object.keys(DEFAULTS).join(', ')}`)
  const expected = typeof DEFAULTS[key]
  if (expected === 'boolean') {
    if (raw !== 'true' && raw !== 'false') die(`${key} must be true or false.`)
    return raw === 'true'
  }
  if (Array.isArray(DEFAULTS[key])) {
    try {
      const value = JSON.parse(raw)
      if (Array.isArray(value) && value.every((item) => typeof item === 'string')) {
        if (key !== 'extraHotkeys') return value
        if (value.length > MAX_HOTKEYS - 1) die(`extraHotkeys can hold at most ${MAX_HOTKEYS - 1} hotkeys.`)
        return value.map(checkHotkey)
      }
    } catch {}
    die(`${key} must be a JSON array of strings, e.g. '["com.tinyspeck.slackmacgap"]'.`)
  }
  if (expected === 'object') {
    try {
      const value = JSON.parse(raw)
      if (
        value &&
        typeof value === 'object' &&
        !Array.isArray(value) &&
        Object.values(value).every((v) => typeof v === 'string')
      ) {
        return value
      }
    } catch {}
    die(`${key} must be a JSON object mapping strings to strings, e.g. '{"clod code": "Claude Code"}'.`)
  }
  if (CHOICES[key] && !CHOICES[key].includes(raw)) die(`${key} must be one of: ${CHOICES[key].join(', ')}.`)
  if (key === 'hotkey') return checkHotkey(raw)
  if (key === 'model') {
    const ids = helperJSON(['models']).map((model) => model.id)
    if (!ids.includes(raw)) die(`unknown model "${raw}". Available: ${ids.join(', ')}.`)
  }
  return raw
}

async function setConfig(key, raw) {
  const value = parseValue(key, raw)
  writeConfig({ ...readConfig(), [key]: value })
  console.log(`${key} = ${JSON.stringify(value)}`)
  await reloadOrRestartIfRunning()
}

async function config(args) {
  const [action, key, ...rest] = args
  if (!action) {
    console.log(`# ${configPath}`)
    console.log(JSON.stringify({ ...DEFAULTS, ...readConfig() }, null, 2))
    return
  }
  if (action === 'set' && key && rest.length > 0) return setConfig(key, rest.join(' '))
  if (action === 'unset' && key) {
    const current = readConfig()
    delete current[key]
    writeConfig(current)
    console.log(`${key} reset to ${JSON.stringify(DEFAULTS[key])}`)
    return reloadOrRestartIfRunning()
  }
  die('usage: yap config [set <key> <value> | unset <key>]')
}

/** Validates a hotkey with the app and returns its canonical spelling. */
function checkHotkey(raw) {
  return helperJSON(['check-hotkey', raw], { quiet: true }).hotkey
}

/** Every hotkey, the main one first: what the running app reports, or else the config. */
function hotkeysOf(state, config) {
  if (Array.isArray(state.hotkeys) && state.hotkeys.length > 0) return state.hotkeys
  return [state.hotkey ?? config.hotkey, ...(config.extraHotkeys ?? [])]
}

async function hotkey(args) {
  const config = { ...DEFAULTS, ...readConfig() }
  const [action, ...rest] = args
  if (args.length === 0) {
    console.log([config.hotkey, ...config.extraHotkeys].join('\n'))
    return
  }
  if ((action === 'add' || action === 'remove') && rest.length > 0) {
    const key = checkHotkey(rest.join('+'))
    const all = [config.hotkey, ...config.extraHotkeys].map(checkHotkey)
    if (action === 'add') {
      if (all.includes(key)) return console.log(`${key} is already a hotkey.`)
      if (all.length >= MAX_HOTKEYS) die(`Yap listens for at most ${MAX_HOTKEYS} hotkeys. Remove one first.`)
      return setConfig('extraHotkeys', JSON.stringify([...config.extraHotkeys, key]))
    }
    const index = all.indexOf(key)
    if (index < 0) die(`${key} is not a hotkey. Hotkeys: ${all.join(', ')}.`)
    if (all.length === 1) die('that is the only hotkey; set another one first.')
    const remaining = all.filter((_, i) => i !== index)
    writeConfig({ ...readConfig(), hotkey: remaining[0], extraHotkeys: remaining.slice(1) })
    console.log(`hotkeys = ${JSON.stringify(remaining)}`)
    return reloadOrRestartIfRunning()
  }
  // Promoting an extra hotkey to the main one takes it out of the extras.
  const key = checkHotkey(args.join('+'))
  const extraHotkeys = config.extraHotkeys.filter((extra) => checkHotkey(extra) !== key)
  writeConfig({ ...readConfig(), hotkey: key, extraHotkeys })
  console.log(`hotkey = ${JSON.stringify(key)}`)
  await reloadOrRestartIfRunning()
}

/** Resolves "Slack" or "com.tinyspeck.slackmacgap" to a bundle identifier. */
function bundleID(app) {
  if (/^[\w-]+(\.[\w-]+)+$/.test(app)) return app
  const result = spawnSync('osascript', ['-e', `id of application ${JSON.stringify(app)}`], { encoding: 'utf8' })
  if (result.status !== 0) die(`no app called "${app}" was found.`)
  return result.stdout.trim()
}

function appName(id) {
  const found = spawnSync('mdfind', [`kMDItemCFBundleIdentifier == '${id}'`], { encoding: 'utf8' })
  const path = found.stdout.split('\n').find((line) => line.endsWith('.app'))
  return path ? path.split('/').pop().replace(/\.app$/, '') : id
}

async function send(args) {
  const [action, ...rest] = args
  const current = { ...DEFAULTS, ...readConfig() }.sendApps
  if (!action) {
    const apps = current.filter((id) => id !== '*')
    if (current.includes('*')) console.log('Yap presses Return after pasting in every app.')
    else if (apps.length === 0) {
      return console.log('Auto-send is off. Turn it on for an app with `yap send add <app>`, or from the menu bar.')
    }
    if (apps.length > 0) {
      console.log(current.includes('*') ? 'Apps kept for when that is turned off:' : 'Yap presses Return after pasting in:')
      for (const id of apps) console.log(`  ${appName(id).padEnd(20)} ${id}`)
    }
    return
  }
  let next
  if (action === 'all') next = [...current.filter((id) => id !== '*'), '*']
  else if (action === 'off') next = []
  else if ((action === 'add' || action === 'remove') && rest.length > 0) {
    const id = bundleID(rest.join(' '))
    const without = current.filter((item) => item !== id)
    next = action === 'add' ? [...without, id] : without
  } else {
    die('usage: yap send [add <app> | remove <app> | all | off]')
  }
  writeConfig({ ...readConfig(), sendApps: next })
  await send([])
  await reloadOrRestartIfRunning()
}

async function model(args) {
  if (args.length > 0) return setConfig('model', args[0])
  const current = { ...DEFAULTS, ...readConfig() }.model
  for (const { id, summary } of helperJSON(['models'])) {
    console.log(`${id === current ? '*' : ' '} ${id.padEnd(18)} ${summary}`)
  }
}

// ---------------------------------------------------------------- one-off commands

function transcribe(args) {
  const json = args.includes('--json')
  const rest = args.filter((arg) => arg !== '--json')
  if (rest.length === 0 || rest[0].startsWith('--')) {
    die('usage: yap transcribe <audio-file> [--model <id>] [--runs <n>] [--raw] [--vocab <a,b>] [--no-learned] [--no-polish] [--json] [--lang <code>] [--translate-to <code>]')
  }
  if (!existsSync(rest[0])) die(`no such file: ${rest[0]}`)

  const result = helperJSON(['transcribe', path.resolve(rest[0]), ...rest.slice(1)], { quiet: json })
  if (json) return console.log(JSON.stringify(result, null, 2))

  const best = Math.min(...result.transcribeMs)
  const speed = Math.round((result.audioSeconds * 1000) / best)
  console.log(result.text)
  const task = result.translateTo ? `, translated ${result.language ?? 'en'} → ${result.translateTo}` : ''
  const boosted = result.boostedTerms?.length ? `, boosted: ${result.boostedTerms.join(', ')}` : ''
  console.error(
    `\n${result.audioSeconds.toFixed(1)} s of audio → ${best.toFixed(0)} ms with ${result.model}` +
      `${result.experimental ? ' (experimental)' : ''} ` +
      `(${speed}× real time, model load ${Math.round(result.loadMs)} ms${task}${boosted})`,
  )
}

const SPEAK_VALUE_FLAGS = new Set(['--tts-engine', '--engine', '--emotion', '--speaker', '--voice', '--lang', '--language', '--output', '-o'])
const SPEAK_USAGE = `Usage: yap speak [text] [options]      (reads stdin when no text is given)

  --tts-engine <id>   phonon (default, ~10 ms first audio) | caramel | neutts | supertonic3 | chatterbox
  --no-auto-delivery  caramel: neutral delivery without automatic tone or pause cues
  --emotion <e>       NeuTTS-2E: neutral | happy | sad | angry | surprised | fearful | disgusted
                      (picks neutts automatically when no engine is given)
  --speaker <name>    caramel: female | male (install in Read Aloud Voice first)
                      neutts: emily | paul | sophie | steven   supertonic3: f1-f5 | m1-m5
  --lang <code>       supertonic3 (31 languages) or chatterbox (18 languages), e.g. de, fr, ja
  --output <file.wav> Also save the audio as a WAV file
  --no-play           Do not play it (use with --output)
  --engines           List engines, emotions, speakers, and languages
  --json              Print the result as JSON`

function speak(args) {
  if (args.includes('--help') || args.includes('-h')) return console.log(SPEAK_USAGE)
  if (args.includes('--engines') || args.includes('--list-engines')) {
    for (const e of helperJSON(['tts-engines'])) {
      const note = e.available ? '' : ' (needs macOS 15)'
      console.log(`${e.default ? '*' : ' '} ${e.id.padEnd(12)} ${e.summary}${note}`)
      if (e.emotions.length) console.log(`  ${''.padEnd(12)} emotions: ${e.emotions.join(', ')}`)
      if (e.speakers.length) console.log(`  ${''.padEnd(12)} speakers: ${e.speakers.join(', ')}`)
      if (e.languages.length > 1) console.log(`  ${''.padEnd(12)} languages: ${e.languages.join(', ')}`)
    }
    return
  }
  const json = args.includes('--json')
  const rest = args.filter((arg) => arg !== '--json')
  // Words that are not flags or flag values; `-` (or no words) reads the text from stdin.
  const hasText = rest.some((arg, i) => !arg.startsWith('-') && !SPEAK_VALUE_FLAGS.has(rest[i - 1]))
  if (!hasText && process.stdin.isTTY) die(`nothing to speak.\n\n${SPEAK_USAGE}`)

  const result = helperJSON(['speak', ...rest], { quiet: json, stdin: hasText ? 'ignore' : 'inherit' })
  if (json) return console.log(JSON.stringify(result, null, 2))
  const voice = [result.speaker, result.emotion, result.language].filter(Boolean).join(', ')
  console.error(
    `${result.audioSeconds.toFixed(1)} s of speech with ${result.engine}${voice ? ` (${voice})` : ''}: ` +
      `first audio ${Math.round(result.firstAudioMs)} ms, model load ${Math.round(result.loadMs)} ms` +
      `${result.output ? `, saved ${result.output}` : ''}`,
  )
}

function download(args) {
  const result = helperJSON(['download', ...(args[0] ? ['--model', args[0]] : [])])
  console.log(`${result.model} is ready.`)
}

function formatClock(seconds) {
  const s = Math.max(0, Math.floor(Number(seconds) || 0))
  const h = Math.floor(s / 3600)
  const m = Math.floor((s % 3600) / 60)
  const rem = s % 60
  return h > 0
    ? `${h}:${String(m).padStart(2, '0')}:${String(rem).padStart(2, '0')}`
    : `${String(m).padStart(2, '0')}:${String(rem).padStart(2, '0')}`
}

async function meeting(args) {
  const [sub, ...rest] = args
  const USAGE_MEETING = `Usage: yap meeting <subcommand>

  start [--title "..."] [--mode dual-channel|single-mic] [--lang auto|en|multilingual]
  stop
  status
  list [--json]
  show <id> [--markdown|--json|--rttm]
  transcribe <audio-file> [--mic <wav> --sys <wav>] [--asr <id>] [--diarizer <id>] [--lang auto|en|multilingual] [--markdown|--json|--rttm]
  rename <id> <speaker-id> <new-name>
  recover
  panel list <id>
  panel get <id> [--panel <panel-id>]
  panel set <id> [--file <path> | --stdin] [--agent <name>]
  panel upsert <id> [--file <path> | --stdin] [--agent <name>]
  panel remove <id> (<panel-id> | --all)
  panel check <id> <panel-id> <item-id> [--done | --undone]`

  if (!sub || sub === 'help' || sub === '--help' || sub === '-h') {
    console.log(USAGE_MEETING)
    return
  }

  switch (sub) {
    case 'start': {
      if (daemonPids().length === 0) die('Yap is not running. Start it with `yap start` first.')
      const result = helperJSON(['meeting', 'start', ...rest], { quiet: false })
      console.log(result.message ?? 'Meeting recording started.')
      break
    }
    case 'stop': {
      if (daemonPids().length === 0) die('Yap is not running.')
      const result = helperJSON(['meeting', 'stop'], { quiet: false })
      console.log(result.message ?? 'Meeting recording stopped; finalizing transcript…')
      break
    }
    case 'status': {
      const state = readJSON(statePath, {})
      if (state.meetingRecording) {
        console.log(`Recording meeting: ${state.meetingTitle ?? state.meetingId} (${formatClock(state.meetingElapsedSeconds)})`)
      } else if (state.meetingPhase && state.meetingPhase !== 'idle') {
        console.log(`Meeting status: ${state.meetingPhase}`)
      } else {
        console.log('No active meeting recording.')
      }
      break
    }
    case 'list': {
      const json = rest.includes('--json')
      const sessions = helperJSON(['meeting', 'list'], { quiet: json })
      if (json) return console.log(JSON.stringify(sessions, null, 2))
      if (!Array.isArray(sessions) || sessions.length === 0) return console.log('No meetings recorded yet.')
      for (const s of sessions) {
        const date = s.createdAt ? new Date(s.createdAt).toLocaleString() : ''
        console.log(
          `${s.id.slice(0, 8)}  ${formatClock(s.durationSeconds).padStart(7)}  ` +
            `${String(s.speakerCount).padStart(2)} spk  ${String(s.wordCount).padStart(5)} words  ` +
            `[${s.status}]  ${s.title} (${date})`,
        )
      }
      break
    }
    case 'show': {
      const id = rest.find((a) => !a.startsWith('--'))
      if (!id) die('usage: yap meeting show <id> [--markdown|--json|--rttm]')
      const format = rest.includes('--json') ? 'json' : rest.includes('--rttm') ? 'rttm' : 'markdown'
      const res = helperJSON(['meeting', 'show', id, '--format', format], { quiet: format === 'json' })
      if (format === 'json') return console.log(JSON.stringify(res, null, 2))
      console.log(res.content ?? '')
      break
    }
    case 'rename': {
      const [id, speakerId, ...nameParts] = rest
      if (!id || !speakerId || nameParts.length === 0) die('usage: yap meeting rename <id> <speaker-id> <new-name>')
      const res = helperJSON(['meeting', 'rename', id, speakerId, nameParts.join(' ')])
      console.log(`Renamed ${speakerId} → ${res.displayName} in meeting ${res.id}.`)
      break
    }
    case 'recover': {
      const res = helperJSON(['meeting', 'recover'])
      console.log(`Recovered ${res.recovered?.length ?? 0} interrupted meeting session(s).`)
      break
    }
    case 'panel':
    case 'panels': {
      await meetingPanel(rest)
      break
    }
    case 'transcribe': {
      const json = rest.includes('--json')
      const rttm = rest.includes('--rttm')
      const md = rest.includes('--markdown') || (!json && !rttm)
      const cleaned = rest.filter((a) => a !== '--json' && a !== '--rttm' && a !== '--markdown')
      const hasDual = cleaned.includes('--mic') && cleaned.includes('--sys')
      const firstFile = !hasDual && cleaned[0] && !cleaned[0].startsWith('--') ? cleaned[0] : null
      if (!hasDual && !firstFile) {
        die('usage: yap meeting transcribe <audio-file> [--asr <id>] [--diarizer <id>] [--lang auto|en|multilingual] [--markdown|--json|--rttm]')
      }
      if (firstFile && !existsSync(firstFile)) die(`no such file: ${firstFile}`)
      const helperArgs = ['meeting-bench']
      if (firstFile) {
        helperArgs.push('--audio', path.resolve(firstFile), ...cleaned.slice(1))
      } else {
        for (let i = 0; i < cleaned.length; i++) {
          if ((cleaned[i] === '--mic' || cleaned[i] === '--sys') && cleaned[i + 1]) {
            helperArgs.push(cleaned[i], path.resolve(cleaned[i + 1]))
            i++
          } else {
            helperArgs.push(cleaned[i])
          }
        }
      }
      const doc = helperJSON(helperArgs, { quiet: json || rttm })
      if (json) return console.log(JSON.stringify(doc, null, 2))
      if (rttm) {
        for (const seg of doc.segments ?? []) {
          const dur = Math.max(0.01, (seg.end ?? 0) - (seg.start ?? 0))
          console.log(`SPEAKER ${doc.id} 1 ${(seg.start ?? 0).toFixed(3)} ${dur.toFixed(3)} <NA> <NA> ${seg.speakerId} <NA> <NA>`)
        }
        return
      }
      if (md) {
        console.log(`# ${doc.title}\n`)
        for (const seg of doc.segments ?? []) {
          console.log(`**[${formatClock(seg.start)}] ${seg.speakerLabel ?? seg.speakerId}**: ${seg.text}\n`)
        }
        const m = doc.metrics ?? {}
        console.error(
          `\n${formatClock(m.durationSeconds)} · ${m.speakerCount ?? 0} speakers · ${m.wordCount ?? 0} words · ` +
            `${(m.rtfx ?? 0).toFixed(1)}× RT · ${Math.round(m.peakMemoryMB ?? 0)} MB peak ` +
            `(ASR=${m.asrEngine}, Diarizer=${m.diarizerEngine})`,
        )
      }
      break
    }
    default:
      die(`unknown meeting subcommand "${sub}".\n\n${USAGE_MEETING}`)
  }
}

/** `yap meeting panel …`: structured, agent-authored panels shown beside a meeting's transcript. */
async function meetingPanel(args) {
  const json = args.includes('--json')
  const pass = args.filter((a) => a !== '--json')
  const [sub] = pass
  if (!sub || sub === 'help' || sub === '--help' || sub === '-h') {
    console.log(`Usage: yap meeting panel <subcommand>

  list <id>                                     Panels on a meeting
  get <id> [--panel <panel-id>]                 Full JSON, with the user's check-offs merged in
  set <id> [--file <path> | --stdin]            Replace all panels
  upsert <id> [--file <path> | --stdin]         Add or update panels by id
  remove <id> (<panel-id> | --all)
  check <id> <panel-id> <item-id> [--done | --undone]

Add --agent <name> to set/upsert to label who wrote the panel.`)
    return
  }
  // stdin is inherited so `… | yap meeting panel upsert <id> --stdin` reaches the helper.
  const result = helperJSON(['meeting', 'panel', ...pass], { quiet: json, stdin: 'inherit' })
  if (json || sub === 'get' || sub === 'show') return console.log(JSON.stringify(result, null, 2))
  switch (sub) {
    case 'list':
    case 'ls': {
      const panels = result.panels ?? []
      if (panels.length === 0) return console.log(`No agent panels on meeting ${result.meetingId}.`)
      for (const p of panels) {
        const by = p.source?.agent ? `  (${p.source.agent})` : ''
        console.log(`${p.id.padEnd(20)} ${String(p.blockCount).padStart(2)} blocks  ${p.title}${by}`)
      }
      break
    }
    case 'set':
    case 'upsert':
      console.log(`Saved ${result.panels?.length ?? 0} panel(s) on meeting ${result.meetingId}: ${(result.panels ?? []).join(', ')}`)
      break
    case 'remove':
    case 'rm':
      console.log(result.removed === 'all' ? 'Removed all agent panels.' : `Removed panel ${result.removed}.`)
      break
    case 'check':
      console.log(`${result.checked ? 'Checked' : 'Unchecked'} ${result.itemId} in ${result.panelId}.`)
      break
    default:
      console.log(JSON.stringify(result, null, 2))
  }
}

const USAGE_HOOK = `Usage: yap hook <subcommand>

  list [--json]                         Show hooks and whether each is approved
  add --id <id> --event <event> [--event <event> …] --cmd "<command>"
      [--name "…"] [--timeout <sec>] [--cwd <dir>] [--env KEY=VAL …]
      [--min-duration <sec>] [--min-words <n>] [--app <bundle-id> …] [--panel <panel-id> …]
      [--created-by <agent>] [--allow-when-history-off] [--disabled] [--replace]
      [--action notify|hud|speak|annotate|open …] [--allow-ambient-text] [--cooldown <sec>]
      [--kind <kind> …] [--speaker <name> …] [--min-confidence <0-1>] [--exclude-unsure]
      [--source ambient|meeting|collab|dictation …] [--hours <from>-<to>]
  remove <id>
  enable <id> | disable <id>
  on | off                              Turn every hook on or off
  test <id> [--event <event>] [--meeting <id>] [--dry-run] [--json]
  logs [--limit <n>] [--hook <id>] [--json]

Events: meeting.started, meeting.stopped, meeting.finalized, meeting.moment_added,
        meeting.notes_updated, ambient.episode_finalized, dictation.completed, meeting.todo_toggled,
        open_loop.changed, ambient.alert, voice.command, dictation.analyzed, privacy.forgotten

Hooks with --action may answer with one stdout line {"yap": 1, "notify": {…}, "hud": {…}, "speak": "…",
"annotate": {"contextSummary": "…"}, "open": "https://…"}; Yap applies only the approved actions.

New hooks never run until you approve them in Yap → Settings → Agents → Event Hooks.`

/** `yap hook …`: local commands Yap runs on meeting and dictation events. */
async function hook(args) {
  const json = args.includes('--json')
  const pass = args.filter((a) => a !== '--json')
  const [sub = 'list', ...rest] = pass
  if (sub === 'help' || sub === '--help' || sub === '-h') return console.log(USAGE_HOOK)
  const known = ['list', 'ls', 'add', 'remove', 'rm', 'enable', 'disable', 'on', 'off', 'test', 'logs', 'log']
  if (!known.includes(sub)) die(`unknown hook subcommand "${sub}".\n\n${USAGE_HOOK}`)
  const result = helperJSON(['hook', sub, ...rest], { quiet: json })
  if (json) return console.log(JSON.stringify(result, null, 2))
  switch (sub) {
    case 'list':
    case 'ls': {
      if (result.failedClosed) console.log(`! ${result.error}\n`)
      const hooks = result.hooks ?? []
      console.log(`Event hooks are ${result.enabled ? 'on' : 'off'} (${result.hooksPath})`)
      if (hooks.length === 0) return console.log('No hooks yet. Add one with `yap hook add`.')
      for (const h of hooks) {
        const mark = h.approvalStatus !== 'approved' ? '…' : h.autoDisabledReason ? '!' : h.enabled ? '✓' : '○'
        const state =
          h.approvalStatus !== 'approved'
            ? h.approvalStatus === 'invalid_seal' ? 'changed, needs approval' : 'needs approval'
            : h.autoDisabledReason ? `paused: ${h.autoDisabledReason}` : h.enabled ? 'on' : 'off'
        console.log(`  ${mark} ${h.id.padEnd(22)} ${state.padEnd(16)} ${h.events.join(', ')}`)
        console.log(`      ${h.command}`)
      }
      if (hooks.some((h) => h.approvalStatus !== 'approved')) {
        console.log('\nApprove pending hooks in Yap → Settings → Agents → Event Hooks.')
      }
      break
    }
    case 'add':
      console.log(`Added hook "${result.hook?.id}" (${(result.hook?.events ?? []).join(', ')}).`)
      console.log('It is pending: approve it in Yap → Settings → Agents → Event Hooks before it runs.')
      console.log(`Try it now with: yap hook test ${result.hook?.id}`)
      break
    case 'remove':
    case 'rm':
      console.log(`Removed hook "${result.id}".`)
      break
    case 'enable':
    case 'disable':
      console.log(`Hook "${result.id}" is ${result.enabled ? 'enabled' : 'disabled'}.`)
      break
    case 'on':
    case 'off':
      console.log(`Event hooks are ${result.enabled ? 'on' : 'off'}.`)
      await reloadOrRestartIfRunning()
      break
    case 'test': {
      if ('wouldRun' in result) return console.log(JSON.stringify(result, null, 2))
      const exit = result.exitCode === null || result.exitCode === undefined ? '' : ` (exit ${result.exitCode})`
      console.log(`${result.status}${exit} in ${result.durationMs} ms`)
      if (result.stdout) console.log(`\n--- stdout\n${result.stdout.trimEnd()}`)
      if (result.stderr) console.log(`\n--- stderr\n${result.stderr.trimEnd()}`)
      if (result.diagnosticHint) console.log(`\n${result.diagnosticHint}`)
      if (result.response) {
        const applied = result.response.wouldApply?.length ? result.response.wouldApply.join(', ') : 'nothing (not approved for these actions)'
        console.log(`\nResponse asked for ${result.response.requested.join(', ')}; a real run would apply ${applied}.`)
      }
      if (result.approvalStatus !== 'approved') {
        console.log('\nNote: this hook is not approved yet, so Yap will not run it on real events.')
      }
      if (result.status !== 'succeeded') process.exitCode = 1
      break
    }
    case 'logs':
    case 'log': {
      const runs = Array.isArray(result) ? result : []
      if (runs.length === 0) return console.log('No hook runs yet.')
      for (const r of runs) {
        const when = new Date(r.startedAt).toLocaleString()
        const exit = r.exitCode === null || r.exitCode === undefined ? '' : ` exit ${r.exitCode}`
        console.log(`${when}  ${r.hookId.padEnd(20)} ${r.event.padEnd(26)} ${r.status}${exit} ${r.durationMs} ms${r.isTestRun ? ' (test)' : ''}`)
      }
      break
    }
  }
}

const USAGE_LOOPS = `Usage: yap loops <subcommand>

  list [--all] [--limit <n>] [--json]   Open loops (commitments Yap heard you make); --all adds done ones
  complete <id>                         Check one off (an unambiguous id prefix is enough)
  reopen <id>                           Mark it open again
  dismiss <id>                          Remove it for good (never re-added)`

/** `yap loops …`: open loops from meetings and ambient. */
async function loops(args) {
  const json = args.includes('--json')
  const pass = args.filter((a) => a !== '--json')
  const [sub = 'list', ...rest] = pass
  if (sub === 'help' || sub === '--help' || sub === '-h') return console.log(USAGE_LOOPS)
  const known = ['list', 'ls', 'complete', 'done', 'reopen', 'dismiss']
  if (!known.includes(sub)) die(`unknown loops subcommand "${sub}".\n\n${USAGE_LOOPS}`)
  const result = helperJSON(['loops', sub, ...rest], { quiet: json })
  if (json) return console.log(JSON.stringify(result, null, 2))
  if (sub === 'list' || sub === 'ls') {
    const items = result.loops ?? []
    if (items.length === 0) return console.log('No open loops.')
    for (const l of items) {
      const mark = l.completed ? '✓' : '○'
      const who = l.withSpeaker ? ` · with ${l.withSpeaker}` : ''
      console.log(`  ${mark} ${l.text}`)
      console.log(`      ${l.id} · ${l.sessionTitle}${who}`)
    }
    return
  }
  console.log(result.message || `${result.change}: ${result.id}`)
}

function history(args) {
  const count = Number(args[0] ?? 10)
  if (!Number.isInteger(count) || count < 1) die('usage: yap history [n]')
  if (!existsSync(historyPath)) return console.log('No dictations yet.')
  const entries = readFileSync(historyPath, 'utf8').trim().split('\n').filter(Boolean).slice(-count)
  for (const line of entries) {
    let entry
    try {
      entry = JSON.parse(line)
    } catch {
      continue
    }
    const text = String(entry.text ?? '').replaceAll('\n', '\n  ')
    console.log(`${new Date(entry.at).toLocaleString()}  (${entry.delivery})\n  ${text}`)
    if (entry.raw) console.log(`  heard: ${entry.raw}`)
    console.log()
  }
}

function sendTime(args) {
  const unknown = args.find((arg) => !['--json', '--reset'].includes(arg))
  if (unknown) die('usage: yap send-time [--json] [--reset]')
  const reset = args.includes('--reset')
  const summary = helperJSON(['send-time', ...(reset ? ['--reset'] : [])], { quiet: true })
  if (args.includes('--json')) return console.log(JSON.stringify(summary, null, 2))
  if (reset) return console.log('Send times cleared.')
  if (summary.offBecause) console.log(`Not timing new dictations: ${summary.offBecause}.`)
  if (!summary.allTime.sampleCount) return console.log('No sent dictations timed yet.')
  const seconds = (value) => `${value.toFixed(1)} s`
  for (const [label, key] of [['Today', 'today'], ['Last 7 days', 'last7Days'], ['Last 30 days', 'last30Days'], ['All (90 days)', 'allTime']]) {
    const stats = summary[key]
    if (!stats.sampleCount) {
      console.log(`${label.padEnd(14)} nothing sent`)
      continue
    }
    console.log(
      `${label.padEnd(14)} average ${seconds(stats.averageStartToSendSeconds)} · median ${seconds(stats.medianStartToSendSeconds)} · p90 ${seconds(stats.p90StartToSendSeconds)}` +
        ` · speaking and delivery ${seconds(stats.averageDeliverySeconds)} · review ${seconds(stats.averageReviewToSendSeconds)}` +
        ` · ${Math.round(stats.uneditedSendRate * 100)}% unedited · ${stats.sampleCount} sent`,
    )
  }
}

function logs(args) {
  if (!existsSync(logPath)) return console.log('No log yet.')
  spawn('tail', ['-n', '50', ...(args.includes('-f') ? ['-f'] : []), logPath], { stdio: 'inherit' })
}

function doctor() {
  let healthy = true
  const check = (ok, label, fix) => {
    console.log(`${ok ? '✓' : '✗'} ${label}`)
    if (!ok) {
      healthy = false
      if (fix) console.log(`    ${fix}`)
    }
  }

  check(process.platform === 'darwin' && process.arch === 'arm64', 'macOS on Apple Silicon')
  const built = existsSync(helper)
  check(built, 'The Yap app is built', 'Run `yap start`, which builds it (a few minutes the first time)')
  if (!built) return process.exit(1)
  check(isCurrent(), 'The Yap app matches the installed version', 'Run `yap restart` to rebuild it')

  const signature = spawnSync('codesign', ['-dvv', app], { encoding: 'utf8' }).stderr ?? ''
  const authority = signature.match(/^Authority=(.+)$/m)?.[1]
  check(true, `Signed: ${authority ?? 'ad-hoc (permissions are asked again after every rebuild)'}`)

  const running = daemonPids().length > 0
  check(running, 'Yap is running', 'Run `yap start`')
  const state = running ? readJSON(statePath, {}) : {}
  const settings = 'System Settings → Privacy & Security'
  if (running) {
    check(state.accessibility === true, 'Accessibility permission', `Enable "Yap" under ${settings} → Accessibility`)
    check(state.paused !== true, 'Yap is switched on', 'Switch it on from the menu bar or with `yap on`')
    if (state.paused !== true) {
      const keys = hotkeysOf(state, { ...DEFAULTS, ...readConfig() })
      check(state.hotkeyActive === true, `${keys.length > 1 ? 'Hotkeys' : 'Hotkey'} ${keys.map((key) => `"${key}"`).join(', ')} ${keys.length > 1 ? 'are' : 'is'} active`, 'Needs the Accessibility permission')
    }
    check(state.microphone === 'granted', 'Microphone permission', `Enable "Yap" under ${settings} → Microphone`)
    check(state.modelReady === true, `Model ${state.model} is loaded`, `Currently: ${state.phase}. See \`yap logs\``)
  }

  const config = { ...DEFAULTS, ...readConfig() }
  if ([config.hotkey, ...config.extraHotkeys].some((key) => key.split('+').some((part) => part === 'fn' || part === 'globe'))) {
    // 0 = do nothing, 1 = change input source, 2 = emoji picker, 3 = dictation
    const usage = spawnSync('defaults', ['read', 'com.apple.HIToolbox', 'AppleFnUsageType'], { encoding: 'utf8' })
    const value = usage.status === 0 ? usage.stdout.trim() : '0'
    check(
      value === '0',
      'The fn/🌐 key is free for Yap',
      'System Settings → Keyboard → "Press 🌐 key to" → Do Nothing, or pick another key: `yap hotkey right_option`',
    )
  }
  let loginEnabled = existsSync(agentPath)
  if (!loginEnabled) {
    const res = spawnSync(helper, ['login-item', 'status'], { encoding: 'utf8' })
    if (res.status === 0) {
      try {
        loginEnabled = Boolean(JSON.parse(res.stdout).enabled)
      } catch {}
    }
  }
  console.log(`${loginEnabled ? '✓' : '·'} Starts at login${loginEnabled ? '' : ': off (`yap install` to enable)'}`)
  process.exit(healthy ? 0 : 1)
}

// ---------------------------------------------------------------- main

const [command, ...args] = process.argv.slice(2)

if (process.platform === 'linux' && command && !['server', 'help', '--help', '-h', '--version', '-v'].includes(command)) {
  die('dictation needs a Mac. On Linux, Yap is a compute server for your devices: `yap server help`.')
}

switch (command) {
  case 'start':
    await start()
    break
  case 'stop':
    await stop()
    break
  case 'restart':
    await stop({ quiet: true })
    await start()
    break
  case 'status':
    process.exit(printStatus() ? 0 : 1)
    break
  case 'on':
  case 'off':
    await setSwitch(command === 'on')
    break
  case 'run':
    run()
    break
  case 'install':
    install()
    break
  case 'uninstall':
    uninstall()
    break
  case 'config':
    await config(args)
    break
  case 'hotkey':
    await hotkey(args)
    break
  case 'send':
    await send(args)
    break
  case 'model':
  case 'models':
    await model(args)
    break
  case 'transcribe':
    transcribe(args)
    break
  case 'speak':
  case 'say':
    speak(args)
    break
  case 'meeting':
  case 'meetings':
    await meeting(args)
    break
  case 'ambient': {
    const [sub = 'status', ...rest] = args
    if (sub === 'help' || sub === '--help' || sub === '-h') {
      console.log(`Usage: yap ambient <subcommand>

  search <terms> [--json]  Search saved speech by phrase, date and speaker (search --help)
  on                       Enable Always-On Ambient recording (local-only, AirPods HFP safe)
  off                      Disable Always-On Ambient recording
  pause [minutes]          Privacy Mute (stops mic immediately; optional snooze duration)
  resume                   Resume ambient listening after Privacy Mute
  forget [15m|1h|episode]  Permanently scrub recent ambient audio & transcripts
  status                   Show ambient status and active microphone route`)
      break
    }
    if (sub === 'search') {
      const result = helperJSON(['ambient', 'search', ...rest], { quiet: rest.includes('--json') })
      if (rest.includes('--json')) console.log(JSON.stringify(result))
      else if (result.message) console.log(result.message)
      else {
        console.log(`${result.total} matches in ${result.sessionsSearched} searched episodes · ${result.lockedSkipped} locked · ${result.unavailable} unavailable · ${result.emptyTranscripts} empty · ${result.timeZone}`)
        for (const { sessionId, match, before, after, phraseOffsetSeconds, phraseTimestamp } of result.hits) {
          console.log(`\n${sessionId} · ${phraseTimestamp ?? match.timestamp} · ${(phraseOffsetSeconds ?? match.offsetSeconds).toFixed(1)}s`)
          for (const line of [...before, match, ...after]) {
            console.log(`${line === match ? '>' : ' '} ${line.timestamp} ${line.speaker}${line.speakerUncertain ? '?' : ''}${line.overlap ? ' (overlap)' : ''}  ${line.text}`)
          }
        }
        if (result.nextOffset != null) console.log(`More matches available with --offset ${result.nextOffset}`)
      }
      break
    }
    const result = helperJSON(['ambient', sub, ...rest], { quiet: false })
    console.log(result.message ?? result.status ?? 'Done.')
    break
  }
  case 'speakers':
  case 'speaker':
  case 'sync':
    forward(command, args)
    break
  case 'server': {
    const { serverCommand, UsageError } = await import('../lib/server/cli.js')
    try {
      await serverCommand(args)
    } catch (error) {
      if (error instanceof UsageError) die(error.message)
      throw error
    }
    break
  }
  case 'makima':
  case 'lyla': {
    requireHelper()
    const result = spawnSync(helper, ['makima', ...args], { stdio: 'inherit' })
    process.exit(result.status ?? 1)
    break
  }
  case 'journal': {
    requireHelper()
    const result = spawnSync(helper, ['journal', ...args], { stdio: 'inherit' })
    process.exit(result.status ?? 1)
    break
  }
  case 'hook':
  case 'hooks':
    await hook(args)
    break
  case 'loops':
  case 'loop':
    await loops(args)
    break
  case 'skill':
  case 'skills': {
    const [sub = 'status', ...rest] = args
    if (sub === 'help' || sub === '--help' || sub === '-h') {
      console.log(`Usage: yap skill <subcommand>

  status [--json]                     Show detected coding agents and Yap skill install state
  install [--agent <id>] [--force]    Install Yap SKILL.md globally across detected coding agents
  uninstall [--agent <id>]            Remove Yap SKILL.md from installed coding agents`)
      break
    }
    const json = rest.includes('--json')
    const pass = rest.filter((a) => a !== '--json')
    const result = helperJSON(['skill', sub, ...pass], { quiet: json })
    if (json) {
      console.log(JSON.stringify(result, null, 2))
      break
    }
    if (sub === 'status' || sub === 'list') {
      const agents = result.agents ?? []
      const targeted = agents.filter((a) => a.isTargeted || a.installState !== 'notInstalled')
      console.log(`Yap skill v${result.skillVersion} (${result.installMethod} · ${result.canonicalDir}: ${result.canonicalState})`)
      if (targeted.length === 0) {
        console.log('No coding agents detected automatically. Run `yap skill install` to install to the universal root.')
      } else {
        for (const a of targeted) {
          const mark = a.installState === 'installed' ? '✓' : a.installState === 'outdated' ? '↻' : '·'
          const via = a.detectedVia ? ` (${a.detectedVia})` : ''
          console.log(`  ${mark} ${a.name.padEnd(16)} ${a.installState.padEnd(13)} ${a.displaySkillsPath}${via}`)
        }
      }
    } else if (sub === 'install') {
      console.log(`Installed Yap skill for ${result.installedCount ?? 0} target(s).`)
      for (const e of result.entries ?? []) {
        console.log(`  · ${e.agentName}: ${e.outcome} (${e.targetPath})`)
      }
    } else if (sub === 'uninstall') {
      console.log(`Removed Yap skill from ${result.removedCount ?? 0} target(s).`)
    }
    break
  }
  case 'download':
    download(args)
    break
  case 'history':
    history(args)
    break
  case 'send-time':
    sendTime(args)
    break
  case 'logs':
    logs(args)
    break
  case 'doctor':
    doctor()
    break
  case undefined:
  case 'help':
  case '--help':
  case '-h':
    console.log(USAGE)
    break
  case '--version':
  case '-v':
    console.log(readJSON(path.join(root, 'package.json'), {}).version)
    break
  default:
    console.error(`yap: unknown command "${command}"\n`)
    console.log(USAGE)
    process.exit(1)
}
