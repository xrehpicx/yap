package com.yapdictate.android.notes

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.yapdictate.android.core.YapNote
import com.yapdictate.android.core.YapNotes

/**
 * The notes laid side by side: a clean sheet first, then yours, the last touched nearest. They
 * keep their places while they're out, so nothing jumps as you write.
 */
@Stable
class NotesDesk(private val notes: YapNotes) {
    var pages by mutableStateOf<List<String>>(emptyList())
        private set
    private val open = HashMap<String, NoteEditing>()
    private var clean = YapNote()

    fun editing(id: String): NoteEditing =
        open.getOrPut(id) { NoteEditing(notes.find(id) ?: if (id == clean.id) clean else YapNote(id = id)) }

    /** Lays them out afresh. The page to start on: the last note touched, or the clean sheet. */
    fun lay(): Int {
        open.clear()
        clean = YapNote(paper = notes.nextPaper())
        pages = listOf(clean.id) + notes.notes.value.map { it.id }
        val last = notes.notes.value.maxByOrNull { it.updatedAtMillis } ?: return 0
        return pages.indexOf(last.id)
    }

    /** Keeps what's on page [id]. Once the clean sheet has something on it, another takes its place. */
    fun keep(id: String) {
        val note = editing(id).current()
        notes.put(note)
        if (id == clean.id && !note.isBlank) {
            clean = YapNote(paper = notes.nextPaper())
            pages = listOf(clean.id) + pages
        }
    }

    fun pin(id: String) {
        editing(id).run { pinned = !pinned }
        keep(id)
    }

    /** Takes note [id] away; [putBack] undoes it. */
    fun remove(id: String): YapNote? {
        open.remove(id)
        pages = pages - id
        return notes.remove(id)
    }

    fun putBack(note: YapNote) {
        notes.put(note)
        if (note.id !in pages) pages = pages.toMutableList().apply { add(1.coerceAtMost(size), note.id) }
    }

    /** All put away: what was emptied goes, the rest is written down. */
    fun clear() {
        for ((id, editing) in open) {
            val note = editing.current()
            if (note.isBlank) notes.remove(id) else notes.put(note)
        }
        open.clear()
        notes.flush()
    }
}
