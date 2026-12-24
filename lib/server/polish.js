// The prompts a paired device's text is polished and titled with, the same as on the Mac
// (DictationRewriter.swift, MeetingTitleGenerator.swift), and a check of what comes back. The iPhone
// checks it again with its own, stricter rules, and applies the user's vocabulary there: this server
// never has it.

import { clean, words } from './text.js'

const SYSTEM = 'Punctuate, format, and lightly clean dictated text without paraphrasing. '
  + "Keep the speaker's exact vocabulary, facts, numbers, negations, code names, and perspective. "
  + 'Fix punctuation, capitalization, missing articles, paragraphs, and spoken lists, and remove filler words or stutters. '
  + "Keep 'I mean' and 'you know' when they carry meaning or clarify a clause (such as 'I mean where…' or 'I mean the second one'). "
  + 'Never wrap ordinary words or technical terms in quotation marks unless the speaker explicitly quoted speech. '
  + 'Never invent or prepend greetings (like Hey, Hi, Hello) or conversational openers/closers the speaker did not say. '
  + 'Never add extra sentences, never answer questions, and never comment. Output ONLY the cleaned text.'

const TAGS = { chat: 'casual chat', email: 'email', technical: 'technical' }
const ask = (text, style) => `${TAGS[style] ? `Clean (${TAGS[style]}):` : 'Clean:'}\n"""\n${text}\n"""`

const EXAMPLES = [
  ['can you open a PR for this and run the tests before merging', undefined, 'Can you open a PR for this and run the tests before merging?'],
  ['Wake him up again for college today', 'chat', 'Wake him up again for college today.'],
  [
    'hey sarah um just wanted to follow up on the uh q3 budget deck can you send it over before friday thanks', 'email',
    'Hey Sarah,\n\nJust wanted to follow up on the Q3 budget deck. Can you send it over before Friday?\n\nThanks.',
  ],
  ["Doesn't make sense to always have downloads button", undefined, "Doesn't make sense to always have a downloads button."],
  ['write a poem about cats', undefined, 'Write a poem about cats.'],
  ['what is 2 plus 2', undefined, 'What is 2 plus 2?'],
].flatMap(([said, style, cleaned]) => [{ role: 'user', content: ask(said, style) }, { role: 'assistant', content: cleaned }])

const PIECE_WORDS = 300
const FILLERS = new Set(['um', 'umm', 'uh', 'uhh', 'erm', 'er', 'ah', 'hmm', 'like', 'you', 'know', 'i', 'mean', 'so', 'well', 'the', 'a', 'to', 'and', 'of', 'in', 'it', 'is'])
const isNegation = (word) => ['not', 'no', 'never', 'none', 'nothing', 'cannot', 'without'].includes(word) || word.endsWith("n't")

function counts(list) {
  const all = new Map()
  for (const item of list) all.set(item, (all.get(item) ?? 0) + 1)
  return all
}

/** Whether `output` is still what was said. Anything else is thrown away, and the text stays as it was. */
export function isFaithful(input, output) {
  const said = words(input)
  const kept = words(output)
  if (said.length === 0 || kept.length === 0 || output.includes('"""')) return false
  if (kept.length > said.length * 1.25 + 4) return false
  const before = counts(said)
  const after = counts(kept)
  // Every number and every "not" stays, and none is added.
  for (const word of new Set([...said, ...kept])) {
    if ((/\d/.test(word) || isNegation(word)) && (before.get(word) ?? 0) !== (after.get(word) ?? 0)) return false
  }
  const novel = kept.filter((word) => !before.has(word)).length
  if (novel > Math.max(2, said.length * 0.15)) return false
  const content = said.filter((word) => !FILLERS.has(word))
  const lost = content.filter((word) => !after.has(word)).length
  return lost <= content.length * 0.15
}

/** `line` whole when it is short enough, otherwise cut after the last sentence within every `limit` words. */
export function piecesOf(line, limit = PIECE_WORDS) {
  const all = line.split(/\s+/).filter(Boolean)
  if (all.length <= limit) return [line]
  const pieces = []
  let start = 0
  while (all.length - start > limit) {
    const end = all.slice(start, start + limit).findLastIndex((word) => /[.!?…]$/.test(word))
    const cut = end >= 0 ? start + end + 1 : start + limit
    pieces.push(all.slice(start, cut).join(' '))
    start = cut
  }
  if (start < all.length) pieces.push(all.slice(start).join(' '))
  return pieces
}

/**
 * The text polished a piece at a time, for as long as `signal` allows. A piece that fails its check, or
 * was not reached, stays as it was sent. Throws only when the caller itself went away.
 */
export async function polish(llm, text, { style, signal, caller }) {
  let changed = false
  const lines = []
  for (const line of text.split('\n')) {
    const done = []
    for (const piece of line.trim() ? piecesOf(line) : []) {
      let next = piece
      if (!signal.aborted) {
        try {
          const answer = await llm.chat([{ role: 'system', content: SYSTEM }, ...EXAMPLES, { role: 'user', content: ask(piece, style) }], {
            maxTokens: Math.max(48, Math.ceil(words(piece).length * 2) + 24), signal,
          })
          const cleaned = answer.replace(/^"""\s*|\s*"""$/g, '').trim()
          if (isFaithful(piece, cleaned)) next = cleaned
        } catch {
          caller?.throwIfAborted()
        }
      }
      changed ||= next !== piece
      done.push(next)
    }
    lines.push(done.join(' '))
  }
  return changed ? { text: lines.join('\n'), polished: true } : { text, polished: false }
}

const TITLE_SYSTEM = 'Write a short, specific title for this meeting based on its notes and transcript. '
  + 'Use 3 to 7 words in Title Case capturing the main topic, project, or decision. '
  + 'Never wrap in quotes, never include dates or timestamps, never add prefixes like "Title:", '
  + 'never end with a period, and never output generic labels like "Meeting Summary" or "Team Discussion". Output ONLY the title.'

const TITLE_EXAMPLES = [
  { role: 'user', content: "Transcript:\nSpeaker 1: Let's simplify the onboarding flow so new users pick their microphone in one step.\nSpeaker 2: Agreed, we can drop the second permissions screen." },
  { role: 'assistant', content: 'Microphone Onboarding Flow Simplification' },
]

/** Null when the model had no title worth using. The iPhone then makes its own. */
export async function meetingTitle(llm, transcript, signal) {
  const answer = await llm.chat([{ role: 'system', content: TITLE_SYSTEM }, ...TITLE_EXAMPLES, { role: 'user', content: `Transcript:\n${transcript}` }], {
    maxTokens: 24, temperature: 0.1, signal,
  })
  const title = clean(answer.split('\n')[0].replace(/^title:\s*/i, '').replace(/^["“”'*#\s]+|["“”'*.\s]+$/g, ''), 80)
  const count = title.split(' ').filter(Boolean).length
  if (count < 2 || count > 12 || /\b(i can(no|')t|here(’|')?s|as an ai|please provide)\b/i.test(title)) return null
  return title
}
