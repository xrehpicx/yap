// Merges the fragments in native/Resources/InfoPlist.d into a built Info.plist, so that a feature
// can bring its own keys without editing build-native.mjs.
//
// Usage:
//   node scripts/plist-fragments.mjs <Info.plist> [fragments folder]
//
// A key may be written in one place only. PlistBuddy keeps the first one it saw, says so, and
// still exits 0, so its words are read as well as its status.

import { spawnSync } from 'node:child_process'
import { existsSync, readdirSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const plistBuddy = '/usr/libexec/PlistBuddy'
const duplicate = 'Duplicate Entry Was Skipped'

export const fragmentsDirectory = path.resolve(import.meta.dirname, '..', 'native', 'Resources', 'InfoPlist.d')

/** The fragments in `directory`, in the order they are merged. None when there is no such folder. */
export function plistFragments(directory = fragmentsDirectory) {
  if (!existsSync(directory)) return []
  const names = readdirSync(directory).filter((name) => name.endsWith('.plist') && !name.startsWith('.'))
  // The name goes into a PlistBuddy command, which splits it at spaces and quotes.
  const odd = names.find((name) => !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name))
  if (odd) throw new Error(`${odd}: a fragment's name may only have letters, digits, ".", "_" and "-"`)
  return names.sort()
}

/** Merges every fragment into `target`. Throws on a duplicate key or a file that is not a dictionary. */
export function mergePlistFragments(target, directory = fragmentsDirectory) {
  const names = plistFragments(directory)
  for (const name of names) {
    // PlistBuddy takes a file it cannot read for a string, and adds that under an empty key.
    const parsed = spawnSync('plutil', ['-convert', 'xml1', '-o', '-', '--', name], { cwd: directory, encoding: 'utf8' })
    if (parsed.status !== 0 || !/<plist[^>]*>\s*<dict/.test(parsed.stdout ?? '')) {
      throw new Error(`${name}: not a property list with a dictionary at its top`)
    }
    const merged = spawnSync(plistBuddy, ['-c', `Merge ${name}`, path.resolve(target)], { cwd: directory, encoding: 'utf8' })
    const said = `${merged.stdout ?? ''}${merged.stderr ?? ''}`.trim()
    if (merged.error || merged.status !== 0 || said.includes(duplicate)) {
      throw new Error(`${name}: ${said || merged.error?.message || `PlistBuddy exited with ${merged.status}`}`)
    }
  }
  return names
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [target, directory] = process.argv.slice(2)
  if (!target) {
    console.error('usage: node scripts/plist-fragments.mjs <Info.plist> [fragments folder]')
    process.exit(2)
  }
  try {
    const names = mergePlistFragments(target, directory ? path.resolve(directory) : undefined)
    console.log(`merged ${names.length ? names.join(', ') : 'no fragments'}`)
  } catch (error) {
    console.error(`yap: Info.plist fragments: ${error.message}`)
    process.exit(1)
  }
}
