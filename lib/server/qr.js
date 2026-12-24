// A QR code for the terminal: bytes, error correction level L, versions 1 to 20. Written out here so
// that the CLI goes on having no dependencies.

const ECC_PER_BLOCK = [0, 7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28]
const BLOCKS = [0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8]
const MAX_VERSION = 20

function rawModules(version) {
  let result = (16 * version + 128) * version + 64
  if (version >= 2) {
    const align = Math.floor(version / 7) + 2
    result -= (25 * align - 10) * align - 55
    if (version >= 7) result -= 36
  }
  return result
}
const dataCodewords = (version) => Math.floor(rawModules(version) / 8) - ECC_PER_BLOCK[version] * BLOCKS[version]

function multiply(x, y) {
  let z = 0
  for (let i = 7; i >= 0; i--) {
    z = (z << 1) ^ ((z >>> 7) * 0x11d)
    z ^= ((y >>> i) & 1) * x
  }
  return z
}

function correction(data, degree) {
  const divisor = new Array(degree).fill(0)
  divisor[degree - 1] = 1
  let root = 1
  for (let i = 0; i < degree; i++) {
    for (let j = 0; j < degree; j++) divisor[j] = multiply(divisor[j], root) ^ (divisor[j + 1] ?? 0)
    root = multiply(root, 2)
  }
  const result = new Array(degree).fill(0)
  for (const byte of data) {
    const factor = byte ^ result.shift()
    result.push(0)
    for (let i = 0; i < degree; i++) result[i] ^= multiply(divisor[i], factor)
  }
  return result
}

function codewords(bytes, version) {
  const bits = []
  const push = (value, length) => {
    for (let i = length - 1; i >= 0; i--) bits.push((value >>> i) & 1)
  }
  const capacity = dataCodewords(version) * 8
  push(4, 4)
  push(bytes.length, version < 10 ? 8 : 16)
  for (const byte of bytes) push(byte, 8)
  push(0, Math.min(4, capacity - bits.length))
  push(0, (8 - (bits.length % 8)) % 8)
  for (let pad = 0xec; bits.length < capacity; pad ^= 0xec ^ 0x11) push(pad, 8)
  const data = []
  for (let i = 0; i < bits.length; i += 8) data.push(parseInt(bits.slice(i, i + 8).join(''), 2))

  const count = BLOCKS[version]
  const ecc = ECC_PER_BLOCK[version]
  const total = Math.floor(rawModules(version) / 8)
  const shortBlocks = count - (total % count)
  const shortLength = Math.floor(total / count) - ecc
  const blocks = []
  for (let i = 0, at = 0; i < count; i++) {
    const length = shortLength + (i < shortBlocks ? 0 : 1)
    const part = data.slice(at, at + length)
    at += length
    blocks.push({ part, check: correction(part, ecc) })
  }
  const result = []
  for (let i = 0; i <= shortLength; i++) for (const { part } of blocks) if (i < part.length) result.push(part[i])
  for (let i = 0; i < ecc; i++) for (const { check } of blocks) result.push(check[i])
  return result
}

const MASKS = [
  (x, y) => (x + y) % 2 === 0,
  (x, y) => y % 2 === 0,
  (x) => x % 3 === 0,
  (x, y) => (x + y) % 3 === 0,
  (x, y) => (Math.floor(x / 3) + Math.floor(y / 2)) % 2 === 0,
  (x, y) => ((x * y) % 2) + ((x * y) % 3) === 0,
  (x, y) => (((x * y) % 2) + ((x * y) % 3)) % 2 === 0,
  (x, y) => (((x + y) % 2) + ((x * y) % 3)) % 2 === 0,
]

function penalty(grid) {
  const size = grid.length
  let result = 0
  const finder = /(?=(10111010000|00001011101))/g
  for (const row of [...grid, ...grid[0].map((_, x) => grid.map((line) => line[x]))]) {
    const text = row.map(Number).join('')
    for (const run of text.match(/0{5,}|1{5,}/g) ?? []) result += run.length - 2
    result += 40 * [...text.matchAll(finder)].length
  }
  for (let y = 0; y < size - 1; y++) {
    for (let x = 0; x < size - 1; x++) {
      if (grid[y][x] === grid[y][x + 1] && grid[y][x] === grid[y + 1][x] && grid[y][x] === grid[y + 1][x + 1]) result += 3
    }
  }
  const dark = grid.flat().filter(Boolean).length
  return result + 10 * Math.floor(Math.abs((dark * 20) / (size * size) - 10))
}

/** The modules of the code, true for dark, without the quiet zone. Null when `text` is too long. */
export function qrModules(text) {
  const bytes = Buffer.from(text)
  let version = 1
  while (version <= MAX_VERSION && 4 + (version < 10 ? 8 : 16) + bytes.length * 8 > dataCodewords(version) * 8) version++
  if (version > MAX_VERSION) return null
  const size = version * 4 + 17
  const grid = Array.from({ length: size }, () => new Array(size).fill(false))
  const fixed = Array.from({ length: size }, () => new Array(size).fill(false))
  const set = (x, y, dark) => {
    if (x < 0 || y < 0 || x >= size || y >= size) return
    grid[y][x] = Boolean(dark)
    fixed[y][x] = true
  }
  for (let i = 0; i < size; i++) {
    set(6, i, i % 2 === 0)
    set(i, 6, i % 2 === 0)
  }
  for (const [cx, cy] of [[3, 3], [size - 4, 3], [3, size - 4]]) {
    for (let dy = -4; dy <= 4; dy++) {
      for (let dx = -4; dx <= 4; dx++) {
        const ring = Math.max(Math.abs(dx), Math.abs(dy))
        set(cx + dx, cy + dy, ring !== 2 && ring !== 4)
      }
    }
  }
  if (version > 1) {
    const count = Math.floor(version / 7) + 2
    const step = Math.ceil((version * 4 + 4) / (count * 2 - 2)) * 2
    const at = [6, ...Array.from({ length: count - 1 }, (_, i) => size - 7 - (count - 2 - i) * step)]
    at.forEach((cy, i) => at.forEach((cx, j) => {
      if ((i === 0 && j === 0) || (i === 0 && j === count - 1) || (i === count - 1 && j === 0)) return
      for (let dy = -2; dy <= 2; dy++) for (let dx = -2; dx <= 2; dx++) set(cx + dx, cy + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1)
    }))
  }
  const format = (mask) => {
    const value = (1 << 3) | mask // 1 is level L
    let rest = value
    for (let i = 0; i < 10; i++) rest = (rest << 1) ^ ((rest >>> 9) * 0x537)
    const bits = ((value << 10) | rest) ^ 0x5412
    const bit = (i) => (bits >>> i) & 1
    for (let i = 0; i <= 5; i++) set(8, i, bit(i))
    set(8, 7, bit(6))
    set(8, 8, bit(7))
    set(7, 8, bit(8))
    for (let i = 9; i < 15; i++) set(14 - i, 8, bit(i))
    for (let i = 0; i < 8; i++) set(size - 1 - i, 8, bit(i))
    for (let i = 8; i < 15; i++) set(8, size - 15 + i, bit(i))
    set(8, size - 8, true)
  }
  format(0)
  if (version >= 7) {
    let rest = version
    for (let i = 0; i < 12; i++) rest = (rest << 1) ^ ((rest >>> 11) * 0x1f25)
    const bits = (version << 12) | rest
    for (let i = 0; i < 18; i++) {
      const [a, b] = [size - 11 + (i % 3), Math.floor(i / 3)]
      set(a, b, (bits >>> i) & 1)
      set(b, a, (bits >>> i) & 1)
    }
  }
  const stream = codewords(bytes, version)
  let index = 0
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5
    for (let i = 0; i < size; i++) {
      for (let j = 0; j < 2; j++) {
        const x = right - j
        const y = ((right + 1) & 2) === 0 ? size - 1 - i : i
        if (fixed[y][x] || index >= stream.length * 8) continue
        grid[y][x] = ((stream[index >>> 3] >>> (7 - (index & 7))) & 1) === 1
        index++
      }
    }
  }
  const flip = (mask) => {
    for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) if (!fixed[y][x] && MASKS[mask](x, y)) grid[y][x] = !grid[y][x]
  }
  let best = { mask: 0, score: Infinity }
  for (let mask = 0; mask < 8; mask++) {
    flip(mask)
    format(mask)
    const score = penalty(grid)
    if (score < best.score) best = { mask, score }
    flip(mask)
  }
  flip(best.mask)
  format(best.mask)
  return grid
}

/** Two rows of modules to a line, black on white whatever the terminal's own colours are. */
export function qrText(text, { margin = 2 } = {}) {
  const grid = qrModules(text)
  if (!grid) return null
  const size = grid.length + margin * 2
  const dark = (x, y) => grid[y - margin]?.[x - margin] === true
  const rows = []
  for (let y = 0; y < size; y += 2) {
    let row = ''
    for (let x = 0; x < size; x++) row += [' ', '▄', '▀', '█'][(dark(x, y) ? 2 : 0) + (dark(x, y + 1) ? 1 : 0)]
    rows.push(`\x1b[38;5;16;48;5;231m${row}\x1b[0m`)
  }
  return rows.join('\n')
}
