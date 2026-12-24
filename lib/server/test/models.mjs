// The stand-in model server by itself, for the Swift tests that run the real `yap server` against it.
import { modelServer } from './helpers.mjs'

const { url } = await modelServer({ after() {} }, {
  transcribe: (body) => (body.includes('diarized_json') ? { segments: [] } : 'so um ship build 42 today'),
  chat: (_, { messages }) => (messages[0].content.startsWith('Write a short') ? 'Build 42 Release Plan' : 'So, ship build 42 today.'),
})
console.log(url)
