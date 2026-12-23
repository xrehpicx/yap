package com.yapdictate.android.ime

import androidx.compose.ui.geometry.Offset
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.acos
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/** One word a swipe could have been. A higher [score] is likelier; only comparable within one decode. */
internal class GlideGuess(
    val word: String,
    var score: Double,
    /** How far the path keeps from the word's own, in key widths. */
    val distance: Double,
    /** How far behind the winner it may be and still be worth offering. */
    val reach: Double,
)

/** Where the letter keys are. Everything is measured in [pitch], the middle of one key to the middle of the next. */
internal class GlideKeys(val x: DoubleArray, val y: DoubleArray, val pitch: Double) {
    companion object {
        fun from(centers: Map<Char, Offset>): GlideKeys? {
            val keys = CharArray(26) { 'a' + it }.map { centers[it] ?: return null }
            // Across the top row, so keys that have been resized still average out.
            val pitch = (keys['p' - 'a'].x - keys['q' - 'a'].x) / 9.0
            if (pitch <= 0) return null
            return GlideKeys(DoubleArray(26) { keys[it].x.toDouble() }, DoubleArray(26) { keys[it].y.toDouble() }, pitch)
        }
    }
}

/** What the decoder may know of the person swiping. */
internal interface GlideHabits {
    /** What [word] gains for being one they use, 0 to 1. */
    fun boost(word: String): Double
    /** What they put in place of [predicted] (lowercase) before, and what each gains for it. */
    fun corrections(predicted: String): Map<String, Double>
}

/**
 * Reads the path of a finger across the letter keys as a word. A port of the decoder in Yap for
 * iPhone (`YapGlideDecoder`), constants and all: its weights were fitted to 15,000 swipes real
 * people made on their phones (swipe.futo.org, MIT), so change them only against real swipes.
 *
 * Only words that start near where the finger came down and end near where it lifted are looked
 * at, a couple of thousand. Each gets a cheap first pass: how far the path keeps from the word's
 * keys, whether it passes them at about the right point, and how long it is. The best 64 get the
 * closer look, in which the path is laid over the word's own with some give, so a corner cut short
 * or a loop is still compared with the stroke it was meant for. That counts where the finger was
 * and which way it was heading. How common a word is, and what the word before leads to, settle
 * what the path leaves open.
 */
internal class GlideDecoder(private val lexicons: List<GlideLexicon>) {

    /** The words [path] could be, likeliest first. [followers] are the words the previous one makes likelier. */
    fun decode(
        path: List<Offset>,
        keys: GlideKeys,
        followers: Map<String, Double> = emptyMap(),
        habits: GlideHabits? = null,
        limit: Int = 3,
    ): List<GlideGuess> {
        val stroke = GlideStroke.of(path, keys) ?: return emptyList()
        val shortlist = shortlist(stroke)
        val bench = GlideBench()
        val found = ArrayList<GlideGuess>(shortlist.size)
        for (i in 0 until shortlist.size) {
            val lexicon = lexicons[shortlist.lexicon[i]]
            val word = shortlist.word[i]
            bench.compare(stroke, lexicon, word)
            if (bench.distance > MAX_DISTANCE) continue
            val text = lexicon.words[word]
            val prior = lexicon.prior[word].toDouble()
            var score = -judged(bench.cost) - prior * PRIOR
            if (followers.isNotEmpty()) followers[text.lowercase()]?.let { score += it * CONTEXT }
            found += GlideGuess(text, score, bench.distance, alternateReach(prior))
        }
        found.sortWith(ORDER)
        if (habits != null) personalize(found, habits)

        val best = found.firstOrNull() ?: return emptyList()
        val seen = HashSet<String>()
        val offered = ArrayList<GlideGuess>(limit)
        for (guess in found) {
            if (best.score - guess.score > guess.reach || !seen.add(guess.word.lowercase())) continue
            offered += guess
            if (offered.size == limit) break
        }
        return offered
    }

    /** The words worth a close look, in no order. */
    private fun shortlist(stroke: GlideStroke): Shortlist {
        val firstKeys = stroke.keysNear(stroke.startX, stroke.startY, START_REACH)
        val lastKeys = stroke.keysNear(stroke.endX, stroke.endY, END_REACH)
        val shortSlide = stroke.length <= SHORT_SLIDE
        val logLength = ln(stroke.length + 0.6)
        val best = Shortlist(SHORTLIST)
        val gap = stroke.gap
        val miss = stroke.miss

        for (l in lexicons.indices) {
            val lexicon = lexicons[l]
            val all = lexicon.keys
            for (first in firstKeys) {
                val sx = stroke.startX - stroke.keyX[first]
                val sy = stroke.startY - stroke.keyY[first]
                val startCost = 4.2 * sx * sx + 5.0 * sy * sy
                for (last in lastKeys) {
                    val ex = stroke.endX - stroke.keyX[last]
                    val ey = stroke.endY - stroke.keyY[last]
                    if (shortSlide && sqrt(sx * sx + sy * sy) + sqrt(ex * ex + ey * ey) > SHORT_SLIDE_ENDS) continue
                    val endsCost = startCost + 1.55 * ex * ex + 3.0 * ey * ey
                    val bucket = first * 26 + last
                    for (slot in lexicon.bucketStart[bucket] until lexicon.bucketStart[bucket + 1]) {
                        val word = lexicon.bucketItems[slot]
                        var cost = endsCost + 0.88 * lexicon.prior[word]
                        // The commonest are first in a bucket: the rest cost more still.
                        if (cost >= best.worst) break
                        val from = lexicon.keyStart[word]
                        val to = lexicon.keyStart[word + 1]

                        // How far the path keeps from the word's keys, and how long the word's own path is.
                        var length = 0.0
                        var worst = 0.0
                        var sum = 0.0
                        var previous = all[from].toInt()
                        for (i in from + 1 until to) {
                            val key = all[i].toInt()
                            length += gap[previous * 26 + key]
                            if (i < to - 1) {
                                val m = miss[key]
                                if (m > worst) worst = m
                                sum += if (m < 1) m else 1.0
                            }
                            previous = key
                        }
                        cost += 2.25 * worst + 0.3 * sum
                        if (cost >= best.worst) continue
                        val ratio = logLength - ln(length + 0.6)
                        cost += 12.7 * ratio * ratio
                        if (cost >= best.worst) continue

                        // Whether it passes them at about the right point of its way.
                        var travelled = 0.0
                        var order = 0.0
                        val scale = if (length > 0) 1 / length else 0.0
                        previous = first
                        for (i in from + 1 until to - 1) {
                            val key = all[i].toInt()
                            travelled += gap[previous * 26 + key]
                            val place = travelled * scale
                            // A key passed twice is taken at whichever time suits.
                            val one = place - stroke.firstVisit[key]
                            val two = place - stroke.secondVisit[key]
                            order += min(min(one * one, two * two), 0.09)
                            previous = key
                        }
                        best.offer(l, word, cost + 18.0 * order)
                    }
                }
            }
        }
        return best
    }

    /**
     * Weighs the words the path allows by what's known of this person; none is added that the path
     * doesn't fit. A correction only counts where the swipe would have been read as the word it
     * corrects, followed from the winner on, so correcting a corrected word holds too.
     */
    private fun personalize(found: MutableList<GlideGuess>, habits: GlideHabits) {
        if (found.size < 2) return
        for (guess in found) guess.score += habits.boost(guess.word).coerceIn(0.0, MAX_BOOST)
        found.sortWith(ORDER)
        var winner = found[0]
        val visited = hashSetOf(winner.word.lowercase())
        while (true) {
            var next: GlideGuess? = null
            var nextScore = winner.score
            for ((intended, bonus) in habits.corrections(winner.word.lowercase())) {
                if (intended in visited) continue
                val guess = found.firstOrNull { it.word.equals(intended, ignoreCase = true) } ?: continue
                val score = guess.score + bonus.coerceIn(0.0, MAX_CORRECTION)
                if (score > nextScore) {
                    next = guess
                    nextScore = score
                }
            }
            winner = next ?: break
            winner.score = nextScore
            visited += winner.word.lowercase()
        }
        found.sortWith(ORDER)
    }

    /** The cheapest few of many: a heap with the dearest of them on top, so most words fall to one comparison. */
    private class Shortlist(private val capacity: Int) {
        val lexicon = IntArray(capacity)
        val word = IntArray(capacity)
        private val cost = DoubleArray(capacity)
        var size = 0
            private set
        /** What a word has to beat to get in; infinite until there are enough. */
        var worst = Double.POSITIVE_INFINITY
            private set

        fun offer(l: Int, w: Int, c: Double) {
            if (c >= worst) return
            if (size < capacity) {
                var child = size++
                set(child, l, w, c)
                while (child > 0 && cost[child] > cost[(child - 1) / 2]) {
                    swap(child, (child - 1) / 2)
                    child = (child - 1) / 2
                }
            } else {
                set(0, l, w, c)
                var parent = 0
                while (true) {
                    var largest = parent
                    for (child in 2 * parent + 1..2 * parent + 2) if (child < capacity && cost[child] > cost[largest]) largest = child
                    if (largest == parent) break
                    swap(parent, largest)
                    parent = largest
                }
            }
            if (size == capacity) worst = cost[0]
        }

        private fun set(i: Int, l: Int, w: Int, c: Double) { lexicon[i] = l; word[i] = w; cost[i] = c }

        private fun swap(a: Int, b: Int) {
            val l = lexicon[a]
            val w = word[a]
            val c = cost[a]
            set(a, lexicon[b], word[b], cost[b])
            set(b, l, w, c)
        }
    }

    internal companion object {
        /** Points both paths are resampled to for the close comparison, and how far out of step two may be. */
        const val SAMPLES = 28
        const val SLACK = 8
        /** The furthest one point can count for, squared: a slip is a slip, however far it went. */
        const val PLACE_LIMIT = 4.0

        /** A word may start this close to where the finger came down, and end this close to where it lifted, in key widths. */
        private const val START_REACH = 1.5
        private const val END_REACH = 2.0
        private const val SHORTLIST = 64
        /** Further than this from every word is no word at all. */
        private const val MAX_DISTANCE = 0.95
        /** One key to the next or the one after: only a word when it keeps close to that word's own ends. */
        private const val SHORT_SLIDE = 1.8
        private const val SHORT_SLIDE_ENDS = 1.45

        private const val PRIOR = 0.25
        const val CONTEXT = 0.176
        private const val MAX_BOOST = 1.0
        private const val MAX_CORRECTION = 2.4

        private val ORDER = compareByDescending<GlideGuess> { it.score }.thenBy { it.word }

        /** The first of what's wrong with a path counts for more than the last. */
        private fun judged(cost: Double) = 1.6 * 2.2 * ln(1 + cost / 2.2)

        /** An everyday word is worth offering for a path that only leans its way; a rare one has to fit nearly as well as the winner. */
        private fun alternateReach(prior: Double) = (1.8 - 0.75 * (prior - 3.7)).coerceIn(0.5, 1.8)
    }
}

/** A finger's path made ready to be held against words, in key widths. */
internal class GlideStroke private constructor(rawX: DoubleArray, rawY: DoubleArray, val length: Double, keys: GlideKeys) {
    val startX = rawX.first()
    val startY = rawY.first()
    val endX = rawX.last()
    val endY = rawY.last()

    /** The path at even steps, and which way it was heading at each. */
    val x = DoubleArray(GlideDecoder.SAMPLES)
    val y = DoubleArray(GlideDecoder.SAMPLES)
    val headingX = DoubleArray(GlideDecoder.SAMPLES)
    val headingY = DoubleArray(GlideDecoder.SAMPLES)

    val keyX = DoubleArray(26) { keys.x[it] / keys.pitch }
    val keyY = DoubleArray(26) { keys.y[it] / keys.pitch }
    /** From the middle of each key to the middle of every other. */
    val gap = DoubleArray(26 * 26) {
        val dx = keyX[it / 26] - keyX[it % 26]
        val dy = keyY[it / 26] - keyY[it % 26]
        sqrt(dx * dx + dy * dy)
    }
    /** How close the path comes to each key, squared. */
    val miss = DoubleArray(26)
    /** How far along the path each key is passed, 0 to 1, and passed again if it is. */
    val firstVisit = DoubleArray(26)
    val secondVisit = DoubleArray(26)
    /** Where the finger turned sharply. */
    val cornerX: DoubleArray
    val cornerY: DoubleArray

    init {
        resample(rawX, rawY, rawX.size, length, x, y)
        headings(x, y, headingX, headingY)

        // A finer copy for following the path key by key: a point every fifth of a key.
        val count = (length / 0.2).coerceIn(GlideDecoder.SAMPLES.toDouble(), MAX_FINE.toDouble()).toInt()
        val fineX = DoubleArray(count)
        val fineY = DoubleArray(count)
        resample(rawX, rawY, rawX.size, length, fineX, fineY)
        val corners = corners(fineX, fineY)
        cornerX = DoubleArray(corners.size) { fineX[corners[it]] }
        cornerY = DoubleArray(corners.size) { fineY[corners[it]] }

        val distances = DoubleArray(count)
        for (key in 0 until 26) {
            var nearest = 0
            for (i in 0 until count) {
                val dx = fineX[i] - keyX[key]
                val dy = fineY[i] - keyY[key]
                distances[i] = dx * dx + dy * dy
                if (distances[i] < distances[nearest]) nearest = i
            }
            miss[key] = min(distances[nearest], GlideDecoder.PLACE_LIMIT)
            firstVisit[key] = nearest / (count - 1.0)
            // The next closest time it came by, having been well away between.
            var again = nearest
            for (step in intArrayOf(-1, 1)) {
                var i = nearest
                var left = false
                while (i in 0 until count) {
                    if (distances[i] > distances[nearest] + 0.8) left = true
                    if (left && distances[i] < 0.7 && (again == nearest || distances[i] < distances[again])) again = i
                    i += step
                }
            }
            secondVisit[key] = again / (count - 1.0)
        }
    }

    /** Every key within [reach] of a point, and the nearest whatever its distance; the closest first. */
    fun keysNear(px: Double, py: Double, reach: Double): List<Int> {
        val distances = DoubleArray(26) {
            val dx = px - keyX[it]
            val dy = py - keyY[it]
            sqrt(dx * dx + dy * dy)
        }
        val limit = max(reach, distances.min())
        return (0 until 26).filter { distances[it] <= limit }.sortedBy { distances[it] }
    }

    companion object {
        private const val MAX_FINE = 96
        /** No finger is this far from the keys, in key widths. */
        private const val MAX_COORDINATE = 1_000.0

        /** Null for a path that goes nowhere, or anywhere no finger can. */
        fun of(path: List<Offset>, keys: GlideKeys): GlideStroke? {
            if (path.size < 2) return null
            val x = DoubleArray(path.size) { path[it].x / keys.pitch }
            val y = DoubleArray(path.size) { path[it].y / keys.pitch }
            // Never true of NaN or infinity, either.
            if (!x.all { abs(it) <= MAX_COORDINATE } || !y.all { abs(it) <= MAX_COORDINATE }) return null
            var length = 0.0
            for (i in 1 until x.size) {
                val dx = x[i] - x[i - 1]
                val dy = y[i] - y[i - 1]
                length += sqrt(dx * dx + dy * dy)
            }
            return if (length > 0.4) GlideStroke(x, y, length, keys) else null
        }

        /** Points spaced evenly along a polyline of [count] points, its two ends included. */
        fun resample(x: DoubleArray, y: DoubleArray, count: Int, length: Double, outX: DoubleArray, outY: DoubleArray) {
            val samples = outX.size
            if (count < 2 || length <= 0) {
                outX.fill(x[0])
                outY.fill(y[0])
                return
            }
            outX[0] = x[0]
            outY[0] = y[0]
            val step = length / (samples - 1)
            var segment = 1
            var segmentStart = 0.0
            var dx = x[1] - x[0]
            var dy = y[1] - y[0]
            var segmentLength = sqrt(dx * dx + dy * dy)
            for (i in 1 until samples - 1) {
                val target = step * i
                while (segment < count - 1 && segmentStart + segmentLength < target) {
                    segmentStart += segmentLength
                    segment++
                    dx = x[segment] - x[segment - 1]
                    dy = y[segment] - y[segment - 1]
                    segmentLength = sqrt(dx * dx + dy * dy)
                }
                val t = if (segmentLength > 0) ((target - segmentStart) / segmentLength).coerceIn(0.0, 1.0) else 0.0
                outX[i] = x[segment - 1] + dx * t
                outY[i] = y[segment - 1] + dy * t
            }
            outX[samples - 1] = x[count - 1]
            outY[samples - 1] = y[count - 1]
        }

        /** Which way a path is going at each point, as a vector one long: from the point before to the point after. */
        fun headings(x: DoubleArray, y: DoubleArray, outX: DoubleArray, outY: DoubleArray) {
            for (i in x.indices) {
                val before = if (i > 0) i - 1 else 0
                val after = if (i < x.size - 1) i + 1 else i
                val dx = x[after] - x[before]
                val dy = y[after] - y[before]
                val length = sqrt(dx * dx + dy * dy)
                outX[i] = if (length > 1e-6) dx / length else 0.0
                outY[i] = if (length > 1e-6) dy / length else 0.0
            }
        }

        /** Where the path turns sharply, measured over two points either side so a wobble isn't one. */
        private fun corners(x: DoubleArray, y: DoubleArray): List<Int> {
            val span = 2
            if (x.size <= 2 * span + 1) return emptyList()
            val turn = DoubleArray(x.size)
            for (i in span until x.size - span) {
                val ax = x[i] - x[i - span]
                val ay = y[i] - y[i - span]
                val bx = x[i + span] - x[i]
                val by = y[i + span] - y[i]
                val la = sqrt(ax * ax + ay * ay)
                val lb = sqrt(bx * bx + by * by)
                if (la > 0.05 && lb > 0.05) turn[i] = acos(((ax * bx + ay * by) / (la * lb)).coerceIn(-1.0, 1.0))
            }
            val found = ArrayList<Int>()
            for (i in span until x.size - span) {
                // The sharpest point of a turn, once.
                if (turn[i] < PI * 55 / 180 || turn[i] < turn[i - 1] || turn[i] <= turn[i + 1]) continue
                val last = found.lastOrNull()
                if (last == null || i - last > span) found += i
                else if (turn[i] > turn[last]) found[found.size - 1] = i
            }
            return found
        }
    }
}

/** The close look: one word at a time against the path, on scratch memory made once. */
private class GlideBench {
    /** How far the path is from the word's own, in key widths. */
    var distance = 0.0
        private set
    /** What everything that's wrong with it counts for. */
    var cost = 0.0
        private set

    private val wordX = DoubleArray(GlideLexicon.MAX_KEYS)
    private val wordY = DoubleArray(GlideLexicon.MAX_KEYS)
    private val idealX = DoubleArray(SAMPLES)
    private val idealY = DoubleArray(SAMPLES)
    private val headingX = DoubleArray(SAMPLES)
    private val headingY = DoubleArray(SAMPLES)
    /** Two rows of the table the paths are laid over each other in: total cost, then the distance and heading in it. */
    private val cells = DoubleArray(6 * WIDTH)
    private var place = 0.0
    private var heading = 0.0

    fun compare(stroke: GlideStroke, lexicon: GlideLexicon, word: Int) {
        val from = lexicon.keyStart[word]
        val count = lexicon.keyStart[word + 1] - from
        var length = 0.0
        for (i in 0 until count) {
            val key = lexicon.keys[from + i].toInt()
            wordX[i] = stroke.keyX[key]
            wordY[i] = stroke.keyY[key]
            if (i > 0) length += stroke.gap[lexicon.keys[from + i - 1] * 26 + key]
        }
        GlideStroke.resample(wordX, wordY, count, length, idealX, idealY)
        GlideStroke.headings(idealX, idealY, headingX, headingY)
        warp(stroke)

        val travel = min(stroke.length, 20.0)
        var total = place * (1.03 + 0.047 * travel) + heading * (3.14 + 0.21 * travel)
        total += 0.77 * squared(stroke.startX - wordX[0]) + 0.96 * squared(stroke.startY - wordY[0])
        total += 0.255 * squared(stroke.endX - wordX[count - 1]) + 0.425 * squared(stroke.endY - wordY[count - 1])
        // Each sharp turn that's at none of the word's keys.
        for (c in stroke.cornerX.indices) {
            var nearest = 1.5
            for (i in 0 until count) nearest = min(nearest, squared(stroke.cornerX[c] - wordX[i]) + squared(stroke.cornerY[c] - wordY[i]))
            total += 0.235 * nearest
        }
        // A path shorter than the word's own. A longer one is only a hand that overshoots.
        val ratio = ln((stroke.length + 0.6) / (length + 0.6))
        if (ratio < 0) total += 2.68 * ratio * ratio
        cost = total
        distance = sqrt(place)
    }

    /**
     * Lays the path over the word's own the way that fits best: each point against one or more of
     * the other's, in order, and never far out of step (dynamic time warping).
     */
    private fun warp(stroke: GlideStroke) {
        // Column 0 of each row is a wall, and so is everything outside the band.
        cells.fill(Double.POSITIVE_INFINITY)
        var above = 0
        var current = 3 * WIDTH
        for (row in 0 until SAMPLES) {
            val x = stroke.x[row]
            val y = stroke.y[row]
            val hx = stroke.headingX[row]
            val hy = stroke.headingY[row]
            val low = max(0, row - GlideDecoder.SLACK)
            val high = min(SAMPLES - 1, row + GlideDecoder.SLACK)
            cells[current + low] = Double.POSITIVE_INFINITY
            for (column in low..high) {
                val dx = x - idealX[column]
                val dy = y - idealY[column]
                val p = min(dx * dx + dy * dy, GlideDecoder.PLACE_LIMIT)
                val h = 1 - (hx * headingX[column] + hy * headingY[column])
                val step = p + 0.12 * h
                // One to the right in memory: column 0 is the wall.
                val here = current + column + 1
                if (row == 0 && column == 0) {
                    cells[here] = 2 * step
                    cells[here + WIDTH] = 2 * p
                    cells[here + 2 * WIDTH] = 2 * h
                    continue
                }
                // Both a step on counts twice, so no way through is favoured for having fewer steps.
                val both = cells[above + column] + 2 * step
                val down = cells[above + column + 1] + step
                val along = cells[here - 1] + step
                val source: Int
                val times: Int
                if (both <= down && both <= along) {
                    cells[here] = both
                    source = above + column
                    times = 2
                } else if (down <= along) {
                    cells[here] = down
                    source = above + column + 1
                    times = 1
                } else {
                    cells[here] = along
                    source = here - 1
                    times = 1
                }
                cells[here + WIDTH] = cells[source + WIDTH] + times * p
                cells[here + 2 * WIDTH] = cells[source + 2 * WIDTH] + times * h
            }
            if (high + 2 < WIDTH) cells[current + high + 2] = Double.POSITIVE_INFINITY
            val swap = above
            above = current
            current = swap
        }
        val end = above + SAMPLES
        place = cells[end + WIDTH] / (2 * SAMPLES)
        heading = cells[end + 2 * WIDTH] / (2 * SAMPLES)
    }

    private fun squared(v: Double) = v * v

    private companion object {
        const val SAMPLES = GlideDecoder.SAMPLES
        const val WIDTH = SAMPLES + 1
    }
}
