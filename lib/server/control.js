// How `yap server pair`, `status` and `revoke` talk to the server that is running: a socket in its own
// folder that only this user can open, with one JSON object a line. Nothing of it is on the network.

import { chmodSync, rmSync } from 'node:fs'
import { connect, createServer } from 'node:net'
import path from 'node:path'
import { createInterface } from 'node:readline'
import { matching, MAX_DEVICES } from './store.js'

export const socketPath = (home) => path.join(home, 'control.sock')
const MAX_LINE = 64 * 1024

function lines(socket, onMessage) {
  createInterface({ input: socket }).on('line', (line) => {
    if (line.length > MAX_LINE) return socket.destroy()
    Promise.resolve().then(() => onMessage(JSON.parse(line))).catch(() => socket.destroy())
  }).on('error', () => {})
}
const say = (socket, value) => void (socket.writable && socket.write(JSON.stringify(value) + '\n'))
const sayLast = (socket, value) => {
  say(socket, value)
  socket.end()
}

/** Null when no server is running here. */
export function reach(home) {
  return new Promise((resolve, reject) => {
    const socket = connect(socketPath(home))
    socket.once('connect', () => resolve(socket))
    socket.once('error', (error) => (['ENOENT', 'ECONNREFUSED', 'ENOTSOCK'].includes(error.code) ? resolve(null) : reject(error)))
  })
}

/** Asks the running server one thing. Null when there is none. */
export async function ask(home, message) {
  const socket = await reach(home)
  if (!socket) return null
  return new Promise((resolve, reject) => {
    lines(socket, (answer) => {
      resolve(answer)
      socket.end()
    })
    socket.on('error', reject)
    socket.on('close', () => reject(new Error('The server hung up')))
    say(socket, message)
  })
}

/** Runs one pairing. `onEvent` hears `code`, `ask`, `paired` and `ended`, and may `reply`. */
export async function pairWith(home, onEvent) {
  const socket = await reach(home)
  if (!socket) return false
  await new Promise((resolve) => {
    lines(socket, (event) => onEvent(event, (reply) => say(socket, reply)))
    socket.on('error', () => {})
    socket.on('close', resolve)
    say(socket, { command: 'pair' })
  })
  return true
}

export async function serveControl(gateway, home, { status, startPairing }) {
  const file = socketPath(home)
  const running = await reach(home)
  if (running) {
    running.destroy()
    throw new Error('Yap Server is already running here')
  }
  rmSync(file, { force: true })
  let pairing = null

  const server = createServer((socket) => {
    socket.on('error', () => {})
    lines(socket, async (message) => {
      if (message.command === 'status') return say(socket, await status())
      if (message.command === 'revoke') {
        const found = matching(gateway.devices.list, String(message.device))
        // One name can be two devices: which of them is meant has to be said by id.
        if (found.length > 1 && message.device !== '--all') return say(socket, { ambiguous: found })
        try {
          return say(socket, { revoked: gateway.revoke(found.map((device) => device.id)) })
        } catch {
          return say(socket, { error: 'The change could not be saved' })
        }
      }
      if (message.command === 'pair') {
        if (pairing) return sayLast(socket, { event: 'ended', why: 'Another pairing is under way.' })
        const started = startPairing()
        if (!started) return sayLast(socket, { event: 'ended', why: `${MAX_DEVICES} devices are paired already. Revoke one first.` })
        const { expiresAt, ...shown } = started
        pairing = { answers: new Map(), next: 1 }
        const mine = pairing
        const end = (why) => {
          if (pairing !== mine) return
          clearTimeout(timer)
          pairing = null
          gateway.code.cancel()
          gateway.stopAsking()
          gateway.onPaired = null
          sayLast(socket, { event: 'ended', why })
        }
        const timer = setTimeout(() => {
          // Somebody is being asked: that has a time limit of its own.
          if (mine.answers.size === 0) end('The code has expired. Run `yap server pair` for a new one.')
        }, expiresAt - Date.now())
        gateway.onAsk = (question, settle, over) => {
          const id = mine.next++
          const answered = (approved) => {
            if (!mine.answers.delete(id)) return
            settle(approved)
            if (!approved) end(over.aborted ? 'Not paired. The device went away, or nobody answered in time.' : 'Not paired.')
          }
          mine.answers.set(id, answered)
          over.addEventListener('abort', () => answered(false))
          say(socket, { event: 'ask', id, ...question })
        }
        gateway.onPaired = (deviceName) => {
          say(socket, { event: 'paired', deviceName })
          end(null)
        }
        socket.on('close', () => end(null))
        return say(socket, { event: 'code', expiresAt, ...shown })
      }
      if (message.answer !== undefined) return pairing?.answers.get(message.id)?.(message.answer === true)
      socket.destroy()
    })
  })
  const mask = process.umask(0o077)
  try {
    await new Promise((resolve, reject) => {
      server.once('error', reject)
      server.listen(file, resolve)
    })
    chmodSync(file, 0o600)
  } finally {
    process.umask(mask)
  }
  return () => {
    server.close()
    rmSync(file, { force: true })
  }
}
