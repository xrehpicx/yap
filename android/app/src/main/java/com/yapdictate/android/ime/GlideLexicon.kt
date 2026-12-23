package com.yapdictate.android.ime

import kotlin.math.ln

/**
 * The words a swipe can be read as, packed so [GlideDecoder] can go through them without touching
 * a `String`. The same list and layout as Yap for iPhone (`YapGlideLexicon`).
 *
 * Each word is kept as it's typed (`I'm`), as the keys a finger passes over (`i`, `m`: letters
 * only, doubles once), and as how common it is. Words are filed by first and last key, which is
 * all it takes to find the couple of thousand a path could be out of twenty-five thousand.
 */
internal class GlideLexicon(entries: Iterable<Pair<String, Int>>) {
    /** The words as they're typed. */
    val words: Array<String>
    /** Every word's keys, 0 for `a` to 25 for `z`, one after another. */
    val keys: ByteArray
    /** Where each word's keys start in [keys]; one more entry than there are words. */
    val keyStart: IntArray
    /** What being uncommon costs each word: zero for the commonest, a few units at most. */
    val prior: FloatArray
    /** Words by first key × 26 + last key: `bucketItems[bucketStart[b] until bucketStart[b + 1]]`, commonest first. */
    val bucketStart = IntArray(26 * 26 + 1)
    val bucketItems: IntArray

    val size: Int get() = words.size

    init {
        val words = ArrayList<String>()
        val paths = ArrayList<ByteArray>()
        val ranks = ArrayList<Int>()
        val seen = HashSet<String>()
        for ((word, rank) in entries) {
            val path = keyPath(word) ?: continue
            if (path.size < 2 || !seen.add(word.lowercase())) continue
            words += word
            paths += path
            ranks += rank
        }
        this.words = words.toTypedArray()
        keyStart = IntArray(words.size + 1)
        for (i in paths.indices) keyStart[i + 1] = keyStart[i] + paths[i].size
        keys = ByteArray(keyStart[words.size])
        for (i in paths.indices) paths[i].copyInto(keys, keyStart[i])
        prior = FloatArray(words.size) { priorCost(ranks[it]) }

        // A counting sort into the buckets, which keeps each one in the order given.
        val bucketOf = IntArray(words.size) { paths[it].first() * 26 + paths[it].last() }
        for (b in bucketOf) bucketStart[b + 1]++
        for (b in 1 until bucketStart.size) bucketStart[b] += bucketStart[b - 1]
        val cursor = bucketStart.copyOf()
        bucketItems = IntArray(words.size)
        for (w in bucketOf.indices) bucketItems[cursor[bucketOf[w]]++] = w
    }

    /** Whether [word] can be swiped, whatever its case. */
    fun contains(word: String): Boolean {
        val path = keyPath(word) ?: return false
        if (path.size < 2) return false
        val bucket = path.first() * 26 + path.last()
        return (bucketStart[bucket] until bucketStart[bucket + 1]).any { words[bucketItems[it]].equals(word, ignoreCase = true) }
    }

    companion object {
        /** Nothing longer than this is ever swiped. */
        const val MAX_KEYS = 24

        /** Reads en_glide.txt: a `#rank` line, then its words. Under `#0` a word's rank is its place in the list. */
        fun parse(source: String): GlideLexicon {
            val entries = ArrayList<Pair<String, Int>>(26_000)
            var tier = 0
            var at = 0
            while (at < source.length) {
                while (at < source.length && source[at] <= ' ') at++
                val from = at
                while (at < source.length && source[at] > ' ') at++
                if (at == from) break
                val piece = source.substring(from, at)
                if (piece[0] == '#') tier = piece.drop(1).toIntOrNull() ?: tier
                else entries += piece to if (tier == 0) entries.size else tier
            }
            return GlideLexicon(entries)
        }

        /** What being at [rank] costs a word against the commonest one: it grows as word frequencies fall. */
        fun priorCost(rank: Int): Float = ln((rank.coerceAtLeast(0) + 40) / 40.0).toFloat()

        /** The keys a finger passes over to swipe [word]; null if it has anything but letters, apostrophes and hyphens. */
        fun keyPath(word: String): ByteArray? {
            val path = ByteArray(MAX_KEYS)
            var n = 0
            for (ch in word) {
                val key = when (ch) {
                    in 'a'..'z' -> ch - 'a'
                    in 'A'..'Z' -> ch - 'A'
                    '\'', '-', '’' -> continue
                    else -> return null
                }
                if (n > 0 && path[n - 1].toInt() == key) continue
                if (n == MAX_KEYS) return null
                path[n++] = key.toByte()
            }
            return path.copyOf(n)
        }
    }
}

/**
 * Which words tend to follow which, for telling apart words a swipe fits equally well: after
 * "looking", a path between "for" and "fir" is "for". Read from en_pairs.txt, a word and then
 * `follower` + how many times likelier it is there, as a natural logarithm from 1 to 6.
 */
internal class GlidePairs(source: String) {
    private val lines = HashMap<String, String>()

    init {
        for (line in source.lineSequence()) {
            val space = line.indexOf(' ')
            if (space > 0) lines[line.substring(0, space)] = line.substring(space + 1)
        }
    }

    /** The words [previous] (lowercase) makes likelier, and by how much. */
    fun followers(previous: String): MutableMap<String, Double> {
        val found = HashMap<String, Double>()
        for (piece in lines[previous]?.split(' ').orEmpty()) {
            if (piece.length > 1) found[piece.dropLast(1)] = (piece.last() - '0').toDouble()
        }
        return found
    }
}
