// Small things about text that more than one module needs.

/** One line that is safe to show in a terminal and on a phone: no control or direction characters. */
export function clean(value, limit) {
  if (typeof value !== 'string') return ''
  const line = value.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Co}\p{Cs}]+/gu, ' ').replace(/\s+/g, ' ').trim()
  return [...line].slice(0, limit).join('').trim()
}

export const wordCount = (text) => text.split(/\s+/).filter(Boolean).length
export const words = (text) => text.toLowerCase().replace(/[’‘]/g, "'").match(/[\p{L}\p{N}]+(?:['.][\p{L}\p{N}]+)*/gu) ?? []
