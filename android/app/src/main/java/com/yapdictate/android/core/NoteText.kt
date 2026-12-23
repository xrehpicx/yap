package com.yapdictate.android.core

import kotlinx.serialization.Serializable

/** How a stretch of a note looks. [wholeLine] ones belong to lines, never to part of one. */
@Serializable
enum class NoteStyle(val wholeLine: Boolean = false) {
    Bold, Italic, Underline, Strike, Highlight, Title(wholeLine = true), Heading(wholeLine = true);

    companion object {
        val lines = entries.filter { it.wholeLine }.toSet()
    }
}

/** [style] from [start] up to but not including [end]. */
@Serializable
data class NoteMark(val style: NoteStyle, val start: Int, val end: Int)

enum class NoteList { Bullet, Number, Todo, Done }

/** The start of a line in a list: "• ", "3. ", "☐ " or "☑ ". It's part of the text, so it survives being copied anywhere. */
class NotePrefix(val kind: NoteList, val length: Int, val number: Int = 0)

/** Put [text] in place of what's from [start] to [end]. */
data class NoteEdit(val start: Int, val end: Int, val text: String) {
    val change: Int get() = text.length - (end - start)
}

/**
 * What typing, deleting and formatting do to a note. Plain functions over text and marks: the
 * editor shows the result, whether it's in the keyboard or in the app.
 */
object NoteText {
    const val BULLET = "• "
    const val TODO = "☐ "
    const val DONE = "☑ "
    private val numbered = Regex("^(\\d{1,3})\\. ")

    // ---------- marks ----------

    /**
     * [marks] once [edit] is made. New text looks like what it replaced, or else like what it
     * follows, unless [typing] says how it should look.
     */
    fun after(marks: List<NoteMark>, edit: NoteEdit, typing: Set<NoteStyle>? = null): List<NoteMark> {
        val (from, to) = edit
        val insertedEnd = from + edit.text.length
        val moved = marks.mapNotNull { m ->
            val start = when {
                m.start < from || m.start == from && to > from -> m.start
                m.start >= to -> m.start + edit.change
                else -> insertedEnd
            }
            val end = when {
                m.end < from -> m.end
                // A title ends with its line: what you type after Enter is ordinary.
                m.end == to && m.style.wholeLine && '\n' in edit.text -> from + edit.text.indexOf('\n')
                m.end >= to -> m.end + edit.change
                else -> from
            }
            if (end > start) m.copy(start = start, end = end) else null
        }
        if (typing == null || edit.text.isEmpty()) return tidy(moved)
        var result = moved
        // A swiped word brings the space before it along; that isn't part of what's bold.
        val word = from + edit.text.length - edit.text.trimStart().length
        for (style in NoteStyle.entries) {
            if (style.wholeLine && style !in typing) continue
            result = without(result, style, from, insertedEnd)
            if (style in typing) result = result + NoteMark(style, if (style.wholeLine) from else word, insertedEnd)
        }
        return tidy(result)
    }

    /** Marks of one style joined where they touch, in order. */
    fun tidy(marks: List<NoteMark>, length: Int = Int.MAX_VALUE): List<NoteMark> {
        val tidy = ArrayList<NoteMark>()
        for ((style, all) in marks.groupBy { it.style }) {
            var open: NoteMark? = null
            for (m in all.sortedBy { it.start }) {
                val mark = NoteMark(style, m.start.coerceIn(0, length), m.end.coerceIn(0, length))
                if (mark.end <= mark.start) continue
                open = when {
                    open == null -> mark
                    mark.start <= open.end -> open.copy(end = maxOf(open.end, mark.end))
                    else -> mark.also { tidy += open!! }
                }
            }
            open?.let { tidy += it }
        }
        return tidy.sortedWith(compareBy({ it.start }, { it.style }))
    }

    /** Whether all of [start] to [end] has [style]. */
    fun covers(marks: List<NoteMark>, style: NoteStyle, start: Int, end: Int) =
        end > start && marks.any { it.style == style && it.start <= start && it.end >= end }

    /** On if any of it is off, off if all of it is on. */
    fun toggle(marks: List<NoteMark>, style: NoteStyle, start: Int, end: Int): List<NoteMark> = when {
        end <= start -> marks
        covers(marks, style, start, end) -> tidy(without(marks, style, start, end))
        else -> tidy(marks + NoteMark(style, start, end))
    }

    private fun without(marks: List<NoteMark>, style: NoteStyle, start: Int, end: Int) = marks.flatMap { m ->
        if (m.style != style || m.end <= start || m.start >= end) listOf(m)
        else listOf(m.copy(end = start), m.copy(start = end)).filter { it.end > it.start }
    }

    /** The styles of what's selected, or of what would be typed at a cursor. */
    fun stylesAt(text: CharSequence, marks: List<NoteMark>, start: Int, end: Int): Set<NoteStyle> {
        if (end > start) return NoteStyle.entries.filterTo(LinkedHashSet()) { covers(marks, it, start, end) }
        return marks.mapNotNullTo(LinkedHashSet()) { m ->
            if (m.style.wholeLine) m.style.takeIf { lineStart(text, start).let { l -> m.start <= l && m.end > l } }
            else m.style.takeIf { m.start < start && start <= m.end }
        }
    }

    /**
     * Whole-line styles stretched over the lines they start on, and off lines they only spilled
     * onto. A line has one of them at most, the one that starts it.
     */
    fun settle(text: CharSequence, marks: List<NoteMark>): List<NoteMark> {
        val (lines, inline) = marks.partition { it.style.wholeLine }
        if (lines.isEmpty()) return tidy(inline, text.length)
        val settled = ArrayList(inline)
        eachLine(text) { start, end ->
            val style = lines.filter { it.start <= start && it.end > start || it.start in start until end }.minByOrNull { it.start }?.style
            if (style != null && end > start) settled += NoteMark(style, start, end)
        }
        // Lines next to each other have a line break between them that neither covers.
        return tidy(settled, text.length)
    }

    // ---------- lines ----------

    fun lineStart(text: CharSequence, at: Int): Int {
        var i = at.coerceIn(0, text.length)
        while (i > 0 && text[i - 1] != '\n') i--
        return i
    }

    fun lineEnd(text: CharSequence, at: Int): Int {
        var i = at.coerceIn(0, text.length)
        while (i < text.length && text[i] != '\n') i++
        return i
    }

    inline fun eachLine(text: CharSequence, from: Int = 0, to: Int = text.length, action: (start: Int, end: Int) -> Unit) {
        var start = lineStart(text, from)
        while (true) {
            val end = lineEnd(text, start)
            action(start, end)
            if (end >= to || end >= text.length) return
            start = end + 1
        }
    }

    fun prefix(text: CharSequence, lineStart: Int): NotePrefix? {
        if (text.startsWith(BULLET, lineStart)) return NotePrefix(NoteList.Bullet, 2)
        if (text.startsWith(TODO, lineStart)) return NotePrefix(NoteList.Todo, 2)
        if (text.startsWith(DONE, lineStart)) return NotePrefix(NoteList.Done, 2)
        if (lineStart >= text.length || !text[lineStart].isDigit()) return null
        val found = numbered.find(text.subSequence(lineStart, minOf(lineStart + 5, text.length))) ?: return null
        return NotePrefix(NoteList.Number, found.value.length, found.groupValues[1].toInt())
    }

    /** The lines from [start] to [end] made into a [kind] list, or out of one if they all are. Last edit first. */
    fun setList(text: CharSequence, start: Int, end: Int, kind: NoteList): List<NoteEdit> {
        val lines = ArrayList<Pair<Int, NotePrefix?>>()
        eachLine(text, start, end) { from, _ -> lines += from to prefix(text, from) }
        fun same(p: NotePrefix?) = p?.kind == kind || kind == NoteList.Todo && p?.kind == NoteList.Done
        val off = lines.all { same(it.second) }
        var number = 0
        return lines.mapNotNull { (from, old) ->
            number++
            val new = if (off) "" else when (kind) {
                NoteList.Bullet -> BULLET
                NoteList.Number -> "$number. "
                NoteList.Todo -> if (old?.kind == NoteList.Done) DONE else TODO
                NoteList.Done -> DONE
            }
            NoteEdit(from, from + (old?.length ?: 0), new).takeIf { text.subSequence(it.start, it.end).toString() != new }
        }.reversed()
    }

    /**
     * What follows a line break typed at [at] in a list: the next item, or, from an item with
     * nothing in it, the way out of the list.
     */
    fun afterBreak(text: CharSequence, at: Int): NoteEdit? {
        val from = lineStart(text, at)
        val prefix = prefix(text, from) ?: return null
        // The cursor was before or inside the prefix: the whole item just moves down.
        if (at < from + prefix.length) return null
        if (text.subSequence(from + prefix.length, at).isBlank() && lineEnd(text, at + 1) == at + 1) return NoteEdit(from, at + 1, "")
        val next = when (prefix.kind) {
            NoteList.Bullet -> BULLET
            NoteList.Number -> "${prefix.number + 1}. "
            NoteList.Todo, NoteList.Done -> TODO
        }
        return NoteEdit(at + 1, at + 1, next)
    }

    /** Numbered items below [at] counted on from the one it's in. Last edit first. */
    fun renumber(text: CharSequence, at: Int): List<NoteEdit> {
        val from = lineStart(text, at)
        var number = prefix(text, from)?.takeIf { it.kind == NoteList.Number }?.number ?: return emptyList()
        val edits = ArrayList<NoteEdit>()
        eachLine(text, from) { start, _ ->
            if (start == from) return@eachLine
            val p = prefix(text, start)?.takeIf { it.kind == NoteList.Number } ?: return edits.reversed()
            number++
            if (p.number != number) edits += NoteEdit(start, start + p.length, "$number. ")
        }
        return edits.reversed()
    }

    /** "- ", "[] ", "# " and the like at the start of a line, once the space is typed: what to put there, and how the line should look. */
    fun shortcut(text: CharSequence, cursor: Int): Pair<NoteEdit, NoteStyle?>? {
        if (cursor < 2 || text[cursor - 1] != ' ') return null
        val from = lineStart(text, cursor)
        return when (text.subSequence(from, cursor).toString()) {
            "- ", "* " -> NoteEdit(from, cursor, BULLET) to null
            "[] ", "[ ] " -> NoteEdit(from, cursor, TODO) to null
            "# " -> NoteEdit(from, cursor, "") to NoteStyle.Title
            "## " -> NoteEdit(from, cursor, "") to NoteStyle.Heading
            else -> null
        }
    }

    /** The first words of a note, without list marks: what to call it. */
    fun title(text: CharSequence): String {
        eachLine(text) { start, end ->
            val line = text.subSequence(start + (prefix(text, start)?.length ?: 0), end).trim()
            if (line.isNotEmpty()) return line.toString()
        }
        return ""
    }

    /** How many boxes are ticked, of how many; null without any. */
    fun progress(text: CharSequence): Pair<Int, Int>? {
        var done = 0
        var all = 0
        eachLine(text) { start, _ ->
            when (prefix(text, start)?.kind) {
                NoteList.Done -> { done++; all++ }
                NoteList.Todo -> all++
                else -> Unit
            }
        }
        return if (all == 0) null else done to all
    }
}
