// What a phone sends, as a WAV in memory. Nothing here, or anywhere in this server, writes audio to disk.

export const SAMPLE_RATE = 16_000
export const MIN_SECONDS = 0.05
export const MAX_SECONDS = 600
export const MAX_AUDIO_BYTES = 12 * 1024 * 1024

/** `code` is for the phone to act on, `message` to show. */
export class RequestError extends Error {
  constructor(status, code, message) {
    super(message)
    this.status = status
    this.code = code
  }
}

const invalid = () => new RequestError(400, 'invalid_audio', 'The audio could not be read')

export function fromBase64(value) {
  if (typeof value !== 'string' || value.length === 0) throw new RequestError(400, 'invalid_audio', 'audioBase64 is empty')
  if (value.length % 4 !== 0 || !/^[A-Za-z0-9+/]+={0,2}$/.test(value)) throw invalid()
  return Buffer.from(value, 'base64')
}

export function checkLength(seconds, { min = MIN_SECONDS, max = MAX_SECONDS } = {}) {
  if (!(seconds >= min) || seconds === 0) throw new RequestError(400, 'audio_too_short', `Audio is shorter than ${min} seconds`)
  if (seconds > max) throw new RequestError(400, 'audio_too_long', `Audio is longer than ${max} seconds`)
}

/** 16 kHz mono 16-bit samples behind a WAV header. */
export function wavOf(pcm) {
  const header = Buffer.alloc(44)
  header.write('RIFF', 0, 'latin1')
  header.writeUInt32LE(36 + pcm.length, 4)
  header.write('WAVEfmt ', 8, 'latin1')
  header.writeUInt32LE(16, 16)
  header.writeUInt16LE(1, 20)
  header.writeUInt16LE(1, 22)
  header.writeUInt32LE(SAMPLE_RATE, 24)
  header.writeUInt32LE(SAMPLE_RATE * 2, 28)
  header.writeUInt16LE(2, 32)
  header.writeUInt16LE(16, 34)
  header.write('data', 36, 'latin1')
  header.writeUInt32LE(pcm.length, 40)
  return Buffer.concat([header, pcm])
}

export const pcmSeconds = (bytes) => bytes / 2 / SAMPLE_RATE

/** How long a WAV really is, from its own chunks. Only plain PCM or float is taken. */
export function wavSeconds(wav) {
  if (wav.length < 12 || wav.toString('latin1', 0, 4) !== 'RIFF' || wav.toString('latin1', 8, 12) !== 'WAVE') throw invalid()
  let bytesPerSecond = 0
  for (let at = 12; at + 8 <= wav.length;) {
    const id = wav.toString('latin1', at, at + 4)
    const size = wav.readUInt32LE(at + 4)
    const start = at + 8
    if (id === 'fmt ' && size >= 16 && start + 16 <= wav.length) {
      const [format, channels, rate, bits] = [wav.readUInt16LE(start), wav.readUInt16LE(start + 2), wav.readUInt32LE(start + 4), wav.readUInt16LE(start + 14)]
      const known = (format === 1 && [16, 24, 32].includes(bits)) || (format === 3 && bits === 32)
      if (!known || channels < 1 || channels > 2 || rate < 8_000 || rate > 192_000) throw invalid()
      bytesPerSecond = rate * channels * (bits / 8)
    } else if (id === 'data') {
      if (!bytesPerSecond) throw invalid()
      // Never what the header claims, only what is there.
      return Math.min(size, wav.length - start) / bytesPerSecond
    }
    at = start + size + (size % 2)
  }
  throw invalid()
}

/** The audio of a `transcribe` request. Compressed formats are not offered: a decoder needs a file. */
export function decode({ format, sampleRate, audioBase64 }) {
  const kind = String(format ?? '').toLowerCase()
  if (kind !== 'pcm16k' && kind !== 'wav') throw new RequestError(400, 'unsupported_format', 'Unsupported audio format')
  if (kind === 'pcm16k' && sampleRate !== SAMPLE_RATE) throw new RequestError(400, 'invalid_request', 'pcm16k audio needs sampleRate 16000')
  const bytes = fromBase64(audioBase64)
  if (bytes.length > MAX_AUDIO_BYTES) throw new RequestError(413, 'too_large', 'Audio is larger than 12 MB')
  if (kind === 'pcm16k' && bytes.length % 2 !== 0) throw invalid()
  const seconds = kind === 'wav' ? wavSeconds(bytes) : pcmSeconds(bytes.length)
  checkLength(seconds)
  return { wav: kind === 'wav' ? bytes : wavOf(bytes), seconds }
}
