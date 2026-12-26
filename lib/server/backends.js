// The two inference servers behind this one, both spoken to the way OpenAI's API is. Yap Server loads
// no model itself.

import { RequestError } from './audio.js'

const PROBE_MS = 1500
const PROBE_LIFETIME_MS = 10_000
const MAX_ANSWER_BYTES = 4 * 1024 * 1024

const unavailable = (message) => new RequestError(503, 'unavailable', message)

/** The body as text, let go of as soon as it is too long, whatever length it said it had, if any. */
async function textWithin(response, limit) {
  const parts = []
  let size = 0
  for await (const part of response.body ?? []) {
    size += part.length
    if (size > limit) throw unavailable('The model server sent too much')
    parts.push(part)
  }
  return new TextDecoder().decode(Buffer.concat(parts))
}

export class Backend {
  #probe = { at: 0, ready: false }
  constructor({ url, model, apiKey }, { fetch = globalThis.fetch } = {}) {
    this.url = url
    this.model = model
    this.fetch = fetch
    this.headers = apiKey ? { authorization: `Bearer ${apiKey}` } : {}
  }
  /** Whether it answers at all. Asked at most every ten seconds. */
  async isReady() {
    if (Date.now() - this.#probe.at < PROBE_LIFETIME_MS) return this.#probe.ready
    let ready = false
    try {
      const response = await this.fetch(`${this.url}/models`, {
        headers: this.headers, redirect: 'error', signal: AbortSignal.timeout(PROBE_MS),
      })
      await response.body?.cancel()
      // whisper.cpp has no list of models and says 404: it is there all the same.
      ready = response.status < 500 && response.status !== 401 && response.status !== 403
    } catch {}
    this.#probe = { at: Date.now(), ready }
    return ready
  }
  async #post(path, init, signal) {
    let response
    try {
      response = await this.fetch(`${this.url}${path}`, {
        method: 'POST', ...init, headers: { ...this.headers, ...init.headers }, redirect: 'error', signal,
      })
    } catch (error) {
      if (signal.aborted) throw signal.reason ?? error
      this.#probe = { at: Date.now(), ready: false }
      throw unavailable('The model server did not answer')
    }
    // Its words are not passed on, nor logged: they may quote what was sent.
    if (!response.ok) {
      await response.body?.cancel().catch(() => {})
      if (response.status === 429 || response.status === 503) throw new RequestError(503, 'busy', 'The model server is busy')
      throw unavailable(`The model server answered ${response.status}`)
    }
    if (Number(response.headers.get('content-length') ?? 0) > MAX_ANSWER_BYTES) {
      await response.body?.cancel().catch(() => {})
      throw unavailable('The model server sent too much')
    }
    try {
      return JSON.parse(await textWithin(response, MAX_ANSWER_BYTES))
    } catch (error) {
      if (signal.aborted) throw signal.reason ?? error
      if (error instanceof RequestError) throw error
      throw unavailable('The model server sent something unreadable')
    }
  }
  #audio(wav, fields, signal) {
    const form = new FormData()
    form.append('file', new Blob([wav], { type: 'audio/wav' }), 'audio.wav')
    for (const [name, value] of Object.entries({ model: this.model, temperature: '0', ...fields })) if (value) form.append(name, value)
    return this.#post('/audio/transcriptions', { body: form }, signal)
  }
  async transcribe(wav, { language, signal }) {
    const answer = await this.#audio(wav, { response_format: 'json', language }, signal)
    if (typeof answer?.text !== 'string') throw unavailable('The model server sent something unreadable')
    // whisper.cpp puts each segment on a line of its own.
    return answer.text.replace(/\s*\n\s*/g, ' ').trim()
  }
  async diarize(wav, { language, signal }) {
    const answer = await this.#audio(wav, { response_format: 'diarized_json', language }, signal)
    if (!Array.isArray(answer?.segments)) throw unavailable('The model server sent something unreadable')
    return answer.segments.slice(0, 10_000).map((segment) => ({
      speaker: String(segment.speaker ?? ''), start: Number(segment.start) || 0, end: Number(segment.end) || 0,
      text: String(segment.text ?? '').trim(),
    }))
  }
  async chat(messages, { maxTokens, temperature = 0, signal }) {
    const answer = await this.#post('/chat/completions', {
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ model: this.model, messages, max_tokens: maxTokens, temperature, stream: false }),
    }, signal)
    const content = answer?.choices?.[0]?.message?.content
    if (typeof content !== 'string') throw unavailable('The model server sent something unreadable')
    // A reasoning model may think aloud first.
    return content.replace(/^\s*<think>[\s\S]*?<\/think>/, '').trim()
  }
  async chatWithTools(messages, { tools, toolChoice, maxTokens, temperature = 0, signal }) {
    const payload = { model: this.model, messages, tools, max_tokens: maxTokens, temperature, stream: false }
    if (toolChoice !== undefined) payload.tool_choice = toolChoice
    const answer = await this.#post('/chat/completions', {
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(payload),
    }, signal)
    const choice = answer?.choices?.[0]
    const message = choice?.message
    if (!message || typeof message !== 'object') throw unavailable('The model server sent something unreadable')
    const rawContent = typeof message.content === 'string' ? message.content : ''
    const content = rawContent.replace(/^\s*<think>[\s\S]*?<\/think>/, '').trim()
    const toolCalls = Array.isArray(message.tool_calls)
      ? message.tool_calls
          .filter((tc) => tc && tc.function && typeof tc.function.name === 'string')
          .map((tc, i) => ({
            id: typeof tc.id === 'string' ? tc.id : `call_${i}`,
            name: tc.function.name,
            arguments: typeof tc.function.arguments === 'string' ? tc.function.arguments : JSON.stringify(tc.function.arguments ?? {}),
          }))
      : []
    return { content, toolCalls, finishReason: typeof choice?.finish_reason === 'string' ? choice.finish_reason : '' }
  }
}

export function makeBackends(config, options) {
  const make = (settings) => (settings ? new Backend(settings, options) : null)
  return { asr: make(config.asr), llm: make(config.llm), diarize: make(config.diarize) }
}
