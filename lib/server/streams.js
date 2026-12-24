// Dictations that arrive a piece at a time. Their audio is in exactly one place, here, for as long as the
// dictation lasts, and is overwritten the moment it is over, whichever way that is.

import { MAX_SECONDS, pcmSeconds, RequestError, SAMPLE_RATE } from './audio.js'

export const IDLE_MS = 45_000
export const MAX_PIECE_SECONDS = 30
const PREVIEW_STEP = SAMPLE_RATE * 2 // one second
const PREVIEW_COMMIT_SECONDS = 12

export function sessionID(value) {
  if (typeof value !== 'string' || !/^[A-Za-z0-9_-]{1,64}$/.test(value)) {
    throw new RequestError(400, 'invalid_session', 'sessionId must be 1 to 64 letters, digits, - or _')
  }
  return value
}

class Stream {
  pieces = []
  bytes = 0
  lastSeq = -1
  isOver = false
  /** What the take reads as so far, and how much of the audio that covers. Only ever a preview. */
  settled = { text: '', bytes: 0 }
  preview = { text: '', bytes: 0, running: null }

  get partialText() {
    return [this.settled.text, this.preview.text].filter(Boolean).join(' ')
  }
  /** A copy of all of it, for whoever asks to overwrite. */
  audio() {
    return Buffer.concat(this.pieces)
  }
  discard() {
    this.isOver = true
    this.preview.running?.abort()
    for (const piece of this.pieces) piece.fill(0)
    this.pieces = []
    this.bytes = 0
  }
}

export class StreamStore {
  #streams = new Map()
  constructor({ max = 4, idleMs = IDLE_MS } = {}) {
    this.max = max
    this.idleMs = idleMs
  }
  get count() {
    return this.#streams.size
  }
  // A stream belongs to the device that started it: another one that guesses its name finds nothing.
  #key = (device, session) => `${device.id}\n${session}`

  #touch(key, stream) {
    clearTimeout(stream.timer)
    stream.timer = setTimeout(() => this.#drop(key), this.idleMs)
    stream.timer.unref()
  }
  #drop(key) {
    const stream = this.#streams.get(key)
    if (!stream) return false
    clearTimeout(stream.timer)
    this.#streams.delete(key)
    stream.discard()
    return true
  }
  /** Adds a piece. One this server already has changes nothing. */
  append(device, session, seq, pcm) {
    const key = this.#key(device, session)
    let stream = this.#streams.get(key)
    if (!stream) {
      if (this.#streams.size >= this.max) throw new RequestError(503, 'busy', `This server is already taking ${this.max} dictations`)
      stream = new Stream()
      this.#streams.set(key, stream)
    }
    this.#touch(key, stream)
    if (seq <= stream.lastSeq) return { stream, accepted: 0, duplicate: true }
    if (pcmSeconds(stream.bytes + pcm.length) > MAX_SECONDS) {
      throw new RequestError(400, 'audio_too_long', `A dictation holds at most ${MAX_SECONDS} seconds`)
    }
    stream.pieces.push(pcm)
    stream.bytes += pcm.length
    stream.lastSeq = seq
    return { stream, accepted: pcm.length, duplicate: false }
  }
  /** The stream taken out whole: from here on only the caller has its audio, and discards it. */
  take(device, session) {
    const key = this.#key(device, session)
    const stream = this.#streams.get(key)
    if (!stream) throw new RequestError(404, 'unknown_session', 'No such stream')
    clearTimeout(stream.timer)
    this.#streams.delete(key)
    stream.preview.running?.abort()
    return stream
  }
  cancel(device, session) {
    return this.#drop(this.#key(device, session))
  }
  purge(device) {
    for (const key of [...this.#streams.keys()]) if (!device || key.startsWith(`${device.id}\n`)) this.#drop(key)
  }
}

/** Reads the end of the take when there is a second more of it. `recognize` gets PCM and a signal. */
export async function previewOnce(stream, recognize) {
  if (stream.isOver || stream.preview.running || stream.bytes - stream.settled.bytes - stream.preview.bytes < PREVIEW_STEP) return
  const running = new AbortController()
  stream.preview.running = running
  const whole = stream.audio()
  const pcm = whole.subarray(stream.settled.bytes)
  try {
    const text = await recognize(pcm, running.signal)
    if (stream.isOver) return
    if (pcmSeconds(pcm.length) >= PREVIEW_COMMIT_SECONDS) {
      stream.settled = { text: [stream.settled.text, text].filter(Boolean).join(' '), bytes: stream.settled.bytes + pcm.length }
      Object.assign(stream.preview, { text: '', bytes: 0 })
    } else {
      Object.assign(stream.preview, { text, bytes: pcm.length })
    }
  } catch {
    // Only a preview: the end of the dictation is read whole.
  } finally {
    whole.fill(0)
    stream.preview.running = null
  }
}
