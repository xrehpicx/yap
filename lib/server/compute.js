// The compute routes, and nothing else. What comes in is held in memory for as long as it takes to
// answer. The log hears counts and times, never a word.

import { availableParallelism, cpus } from 'node:os'
import { spawnSync } from 'node:child_process'
import { checkLength, decode, fromBase64, MIN_SECONDS, MAX_SECONDS, pcmSeconds, RequestError, SAMPLE_RATE, wavOf } from './audio.js'
import { KIND } from './pair.js'
import { meetingTitle, polish } from './polish.js'
import { MAX_PIECE_SECONDS, previewOnce, sessionID, StreamStore } from './streams.js'
import { clean, wordCount } from './text.js'

const MB = 1024 * 1024
const ANSWER_MARGIN_MS = 500
const MIN_POLISH_MS = 1000
const POLISH_MS = 20_000
const JOB_MS = 110_000
const STYLES = new Set(['standard', 'chat', 'email', 'technical'])

/** Every compute route there is, and the most its opened body may hold. */
export const COMPUTE_ROUTES = {
  'GET /v1/compute/capabilities': 1024,
  'POST /v1/compute/transcribe': 16 * MB,
  'POST /v1/compute/diarize': 16 * MB,
  'POST /v1/compute/polish': 256 * 1024,
  'POST /v1/compute/meeting-title': 128 * 1024,
  'POST /v1/compute/chat': 1024 * 1024,
  'POST /v1/compute/stream/chunk': 2 * MB,
  'POST /v1/compute/stream/finish': 16 * 1024,
  'POST /v1/compute/stream/cancel': 16 * 1024,
}

const bad = (message, code = 'invalid_request') => new RequestError(400, code, message)

/** So many jobs at a time. Whoever waits too long for a turn hears `busy` and goes elsewhere. */
export class Slots {
  #waiting = []
  constructor(size) {
    this.size = size
    this.used = 0
  }
  get isFull() {
    return this.used >= this.size
  }
  async run(waitMs, signal, work) {
    if (this.isFull) await this.#turn(waitMs, signal)
    else this.used++
    try {
      return await work()
    } finally {
      const next = this.#waiting.shift()
      if (next) next()
      else this.used--
    }
  }
  #turn(waitMs, signal) {
    return new Promise((resolve, reject) => {
      const done = (settle) => {
        clearTimeout(timer)
        signal.removeEventListener('abort', gone)
        this.#waiting = this.#waiting.filter((one) => one !== turn)
        settle()
      }
      const turn = () => done(resolve)
      const gone = () => done(() => reject(signal.reason))
      const timer = setTimeout(() => done(() => reject(new RequestError(503, 'busy', 'This server is busy'))), waitMs)
      signal.addEventListener('abort', gone)
      this.#waiting.push(turn)
    })
  }
}

/** "NVIDIA GeForce RTX 4090", or the processor. What tells two servers apart in a list. */
export function detectHardware() {
  try {
    const found = spawnSync('nvidia-smi', ['--query-gpu=name', '--format=csv,noheader'], { encoding: 'utf8', timeout: 2000 })
    const name = found.status === 0 ? clean(found.stdout.split('\n')[0], 64) : ''
    if (name) return name
  } catch {}
  return clean(cpus()[0]?.model ?? '', 64) || `Linux, ${availableParallelism()} cores`
}

export class Compute {
  constructor(config, backends, { log = () => {}, slots = new Slots(config.maxJobs), streams = new StreamStore() } = {}) {
    Object.assign(this, { config, backends, log, slots, streams })
    this.hardware = config.hardware || detectHardware()
  }

  async isAvailable() {
    return !this.slots.isFull && Boolean(await this.backends.asr?.isReady())
  }

  async capabilities() {
    const [asrReady, llmReady] = await Promise.all([this.backends.asr?.isReady() ?? false, this.backends.llm?.isReady() ?? false])
    return {
      kind: KIND,
      enabled: true,
      macName: this.config.name,
      macModel: this.hardware,
      asrModel: this.#asrModel,
      asrReady,
      // The words come back as they were heard: the device formats them, with a vocabulary it keeps to itself.
      formatterReady: false,
      repairReady: false,
      llmModel: this.backends.llm?.model ?? null,
      llmRunning: llmReady,
      llmInstalled: llmReady,
      llmEnabled: Boolean(this.backends.llm),
      supportsAudioFormats: ['pcm16k', 'wav'],
      busy: this.slots.isFull,
      supportsStreaming: Boolean(this.backends.asr),
      maxStreamDictationSeconds: MAX_SECONDS,
      supportsRemoteSession: false,
      supportsChat: Boolean(this.backends.llm),
      supportsDiarization: Boolean(this.backends.diarize),
    }
  }
  get #asrModel() {
    return this.backends.asr ? this.backends.asr.model || 'Speech model' : ''
  }

  #backend(name) {
    const backend = this.backends[name]
    if (!backend) throw new RequestError(503, 'unavailable', name === 'llm' ? 'No language model is set up on this server' : 'No speech model is set up on this server')
    return backend
  }

  /** `caller` is aborted when the device hangs up or is unpaired: no model works for nobody. */
  async respond(route, body, { device, caller }) {
    const signal = AbortSignal.any([caller, AbortSignal.timeout(JOB_MS)])
    const started = performance.now()
    const context = { device, caller, signal, started, ms: () => Math.round(performance.now() - started) }
    switch (route) {
      case 'GET /v1/compute/capabilities': return this.capabilities()
      case 'POST /v1/compute/transcribe': return this.#transcribe(body, context)
      case 'POST /v1/compute/diarize': return this.#diarize(body, context)
      case 'POST /v1/compute/polish': return this.#polish(body, context)
      case 'POST /v1/compute/meeting-title': return this.#title(body, context)
      case 'POST /v1/compute/chat': return this.#chat(body, context)
      case 'POST /v1/compute/stream/chunk': return this.#chunk(body, context)
      case 'POST /v1/compute/stream/finish': return this.#finish(body, context)
      case 'POST /v1/compute/stream/cancel': {
        const session = sessionID(body.sessionId)
        return { sessionId: session, cancelled: this.streams.cancel(device, session) }
      }
    }
  }

  /** The recognizer, then the language model when there is one, it is wanted, and there is time left. */
  async #read(wav, { language, wantsPolish, style, budgetMs }, context) {
    const asr = this.#backend('asr')
    const at = performance.now()
    const rawText = await asr.transcribe(wav, { language: language || this.config.language, signal: context.signal })
    const asrMs = Math.round(performance.now() - at)
    let result = { text: rawText, polished: false }
    let polishMs = 0
    const left = budgetMs > 0 ? budgetMs - context.ms() - ANSWER_MARGIN_MS : POLISH_MS
    if (wantsPolish && this.backends.llm && rawText && left >= MIN_POLISH_MS) {
      const from = performance.now()
      const signal = AbortSignal.any([context.signal, AbortSignal.timeout(Math.min(left, POLISH_MS))])
      result = await polish(this.backends.llm, rawText, { style, signal, caller: context.caller })
      polishMs = Math.round(performance.now() - from)
    }
    return { rawText, text: result.text, polished: result.polished, asrMs, polishMs }
  }

  async #transcribe(body, context) {
    const { wav, seconds } = decode(body)
    body.audioBase64 = ''
    const decodeMs = context.ms()
    // A polish that undid a switch the user has off would be a bug: the same rule as on the Mac.
    const wantsPolish = [body.enablePolish, body.removeFillers, body.smartPunctuation, body.autoCapitalization].every((on) => on !== false)
    try {
      const read = await this.slots.run(500, context.signal, () =>
        this.#read(wav, { wantsPolish, style: styleOf(body.style), budgetMs: budgetOf(body) }, context))
      this.log('transcribe', { audio_s: round(seconds), words: wordCount(read.rawText), ms: context.ms(), polished: read.polished })
      return {
        requestId: typeof body.requestId === 'string' ? clean(body.requestId, 64) : undefined,
        rawText: read.rawText, formattedText: read.text, macName: this.config.name, asrModel: this.#asrModel,
        llmModel: this.backends.llm?.model ?? null, polishApplied: read.polished, audioSeconds: round(seconds),
        timingsMs: { decode: decodeMs, asr: read.asrMs, neural: 0, polish: read.polishMs, total: context.ms() },
      }
    } finally {
      wav.fill(0)
    }
  }

  async #diarize(body, context) {
    const backend = this.#backend('diarize')
    const { wav, seconds } = decode(body)
    body.audioBase64 = ''
    try {
      const segments = await this.slots.run(500, context.signal, () =>
        backend.diarize(wav, { language: this.config.language, signal: context.signal }))
      this.log('diarize', { audio_s: round(seconds), segments: segments.length, ms: context.ms() })
      return { segments, audioSeconds: round(seconds), macName: this.config.name, ms: context.ms() }
    } finally {
      wav.fill(0)
    }
  }

  async #polish(body, context) {
    const text = textOf(body.text, 100 * 1024, 'Text')
    const llm = this.#backend('llm')
    if (!(await llm.isReady())) throw new RequestError(503, 'unavailable', 'The language model is not answering')
    const signal = AbortSignal.any([context.signal, AbortSignal.timeout(POLISH_MS)])
    const result = await this.slots.run(500, context.signal, () =>
      polish(llm, text, { style: styleOf(body.style), signal, caller: context.caller }))
    this.log('polish', { words: wordCount(text), ms: context.ms(), polished: result.polished })
    return { formattedText: result.text, polished: result.polished, macName: this.config.name, llmModel: llm.model, ms: context.ms() }
  }

  async #title(body, context) {
    const transcript = textOf(body.transcript, 32 * 1024, 'Transcript')
    const llm = this.#backend('llm')
    const title = await this.slots.run(500, context.signal, () => meetingTitle(llm, transcript, context.signal))
    this.log('meeting-title', { words: wordCount(transcript), ms: context.ms(), titled: title !== null })
    return { title, macName: this.config.name, llmModel: llm.model, ms: context.ms() }
  }

  /** For a Mac's own prompts, and for Makima on an iPhone: a question and the lines (or tool calls) found for it. The model is this server's to choose, and nothing else is passed through. */
  async #chat(body, context) {
    const llm = this.#backend('llm')
    if (!Array.isArray(body.messages) || body.messages.length === 0 || body.messages.length > 64) throw bad('messages must be a list')
    const tools = Array.isArray(body.tools) && body.tools.length > 0 ? body.tools : undefined
    const messages = body.messages.map((message) => {
      const allowedRoles = tools ? ['system', 'user', 'assistant', 'tool'] : ['system', 'user', 'assistant']
      if (!allowedRoles.includes(message?.role)) throw bad('Invalid message')
      if (message.content !== null && message.content !== undefined && typeof message.content !== 'string') throw bad('Invalid message')
      const out = { role: message.role, content: typeof message.content === 'string' ? message.content : '' }
      if (message.role === 'tool') {
        if (typeof message.tool_call_id !== 'string' || !message.tool_call_id) throw bad('Invalid tool message')
        out.tool_call_id = message.tool_call_id
        if (typeof message.name === 'string') out.name = message.name
      }
      if (tools && message.role === 'assistant' && Array.isArray(message.tool_calls) && message.tool_calls.length > 0) {
        out.tool_calls = message.tool_calls
      }
      return out
    })
    const maxTokens = Math.min(4096, Math.max(1, Math.trunc(Number(body.maxTokens) || 512)))
    const temperature = Math.min(2, Math.max(0, Number(body.temperature) || 0))
    const toolChoice = typeof body.toolChoice === 'string' || (body.toolChoice && typeof body.toolChoice === 'object') ? body.toolChoice : undefined
    const result = await this.slots.run(2000, context.signal, () =>
      tools
        ? llm.chatWithTools(messages, { tools, toolChoice, maxTokens, temperature, signal: context.signal })
        : llm.chat(messages, { maxTokens, temperature, signal: context.signal }))
    if (typeof result === 'string') {
      this.log('chat', { messages: messages.length, words: wordCount(result), ms: context.ms() })
      return { content: result, llmModel: llm.model, ms: context.ms() }
    }
    this.log('chat', { messages: messages.length, words: wordCount(result.content), toolCalls: result.toolCalls.length, ms: context.ms() })
    return { content: result.content, toolCalls: result.toolCalls, finishReason: result.finishReason, llmModel: llm.model, ms: context.ms() }
  }

  async #chunk(body, context) {
    const asr = this.#backend('asr')
    const session = sessionID(body.sessionId)
    if (!Number.isSafeInteger(body.seq) || body.seq < 0) throw bad('seq must not be negative')
    dictationOnly(body.mode)
    if (!['pcm16', 'pcm16k'].includes(String(body.format).toLowerCase()) || body.sampleRate !== SAMPLE_RATE) {
      throw bad('Pieces must be pcm16 at 16000 Hz', 'unsupported_format')
    }
    const pcm = fromBase64(body.audioBase64)
    body.audioBase64 = ''
    let taken
    try {
      if (pcm.length % 2 !== 0) throw bad('The audio could not be read', 'invalid_audio')
      checkLength(pcmSeconds(pcm.length), { min: 0, max: MAX_PIECE_SECONDS })
      taken = this.streams.append(context.device, session, body.seq, pcm)
    } finally {
      // Otherwise the stream has it now, and overwrites it when it is over.
      if (!taken || taken.duplicate) pcm.fill(0)
    }
    const { stream, accepted, duplicate } = taken
    // Nobody waits for a preview, so it only runs when nothing else does.
    if (!duplicate && this.slots.used === 0) {
      previewOnce(stream, (audio, signal) => this.slots.run(0, signal, async () => {
        const wav = wavOf(audio)
        try {
          return await asr.transcribe(wav, { language: this.config.language, signal: AbortSignal.any([signal, AbortSignal.timeout(JOB_MS)]) })
        } finally {
          wav.fill(0)
        }
      }))
    }
    return {
      sessionId: session, seq: body.seq, partialText: stream.partialText, acceptedBytes: accepted,
      bufferedSeconds: round(pcmSeconds(stream.bytes)), ...(duplicate ? { duplicate: true } : {}),
    }
  }

  async #finish(body, context) {
    const session = sessionID(body.sessionId)
    dictationOnly(body.mode)
    if (body.language && !/^[A-Za-z]{2,3}(-[A-Za-z0-9-]{1,30})?$/.test(body.language)) throw bad('language must be a tag like en or pt-BR')
    const stream = this.streams.take(context.device, session)
    const pcm = stream.audio()
    stream.discard()
    const seconds = pcmSeconds(pcm.length)
    const wantsPolish = body.applyPolish !== false
    const wav = wavOf(pcm)
    pcm.fill(0)
    try {
      let read = null
      let waitMs = 0
      if (seconds >= MIN_SECONDS) {
        read = await this.slots.run(2000, context.signal, () => {
          waitMs = context.ms()
          return this.#read(wav, { language: body.language?.split('-')[0].toLowerCase(), wantsPolish, budgetMs: budgetOf(body) }, context)
        })
      }
      this.log('stream', { audio_s: round(seconds), words: wordCount(read?.rawText ?? ''), ms: context.ms(), polished: read?.polished ?? false })
      return {
        sessionId: session, rawText: read?.rawText ?? '', polishedText: read?.polished ? read.text : null,
        modelUsed: read ? [this.#asrModel, read.polished ? this.backends.llm.model : null].filter(Boolean).join(' + ') : null,
        elapsedMs: context.ms(), audioSeconds: round(seconds), polishApplied: read?.polished ?? false,
        ...(read ? { timingsMs: { wait: waitMs, asr: read.asrMs, neural: 0, polish: read.polishMs, total: context.ms() } } : {}),
      }
    } finally {
      wav.fill(0)
    }
  }
}

const round = (value) => Math.round(value * 100) / 100
const styleOf = (value) => (STYLES.has(String(value).toLowerCase()) ? String(value).toLowerCase() : 'standard')
const budgetOf = (body) => (Number.isFinite(body.budgetMs) && body.budgetMs > 0 ? Math.min(body.budgetMs, JOB_MS) : 0)

function dictationOnly(mode) {
  const name = String(mode).toLowerCase()
  // Conversations are not this server's: only what somebody dictates on purpose is taken.
  if (name === 'ambient' || name === 'meeting') throw new RequestError(403, 'disabled', 'This server takes dictations only')
  if (name !== 'dictation') throw bad('Unsupported mode', 'unsupported_mode')
}

function textOf(value, limit, what) {
  if (typeof value !== 'string') throw bad('Invalid JSON body')
  if (Buffer.byteLength(value) > limit) throw bad(`${what} is longer than ${limit / 1024} KB`, 'text_too_long')
  if (!value.trim()) throw bad(`${what} is empty`, 'empty_text')
  return value
}
