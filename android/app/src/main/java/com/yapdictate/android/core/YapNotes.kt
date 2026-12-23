package com.yapdictate.android.core

import android.content.Context
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import java.io.File
import java.util.UUID

@Serializable
data class YapNote(
    val id: String = UUID.randomUUID().toString(),
    val text: String = "",
    val marks: List<NoteMark> = emptyList(),
    /** Which paper it's on: the theme's own come first, then the ones that are the same in every theme. */
    val paper: Int = 0,
    /** Its first line is the title, even while there's nothing on it. Older notes get theirs when they're next opened. */
    val titled: Boolean = false,
    val pinned: Boolean = false,
    val createdAtMillis: Long = System.currentTimeMillis(),
    val updatedAtMillis: Long = createdAtMillis,
) {
    val isBlank: Boolean get() = text.isBlank()

    /** With a first line for the title: the one it has, if that was styled as one, or else a new one above what's there. */
    fun withTitle(): YapNote = when {
        titled && '\n' in text -> this
        titled || marks.any { it.style == NoteStyle.Title && it.start == 0 } -> copy(text = if ('\n' in text) text else text + "\n", titled = true)
        else -> copy(text = "\n" + text, marks = marks.map { it.copy(start = it.start + 1, end = it.end + 1) }, titled = true)
    }

    /** To look at rather than write in: no empty line where a title would go, nor any at the end. */
    fun forShow(): YapNote {
        val from = text.length - text.trimStart('\n').length
        val end = text.trimEnd().length.coerceAtLeast(from)
        return copy(
            text = text.substring(from, end),
            marks = marks.map { it.copy(start = (it.start - from).coerceAtLeast(0), end = minOf(it.end, end) - from) }.filter { it.end > it.start }
        )
    }

    companion object {
        /** Papers that follow the theme. */
        const val THEME_PAPERS = 4
        const val PAPERS = THEME_PAPERS + 11
    }
}

/** Your notes, on this phone. The keyboard and the app write the same ones. */
class YapNotes(context: Context, private val scope: CoroutineScope) {
    private val file = File(context.filesDir, "yap_store/notes.json")
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val list = ListSerializer(YapNote.serializer())
    private var saving: Job? = null

    private val _notes = MutableStateFlow(read())
    /** Pinned first, then the one you touched last. */
    val notes: StateFlow<List<YapNote>> = _notes.asStateFlow()

    fun find(id: String): YapNote? = _notes.value.firstOrNull { it.id == id }

    /** Keeps [note] as it is now. An empty one that was never kept isn't worth it. */
    fun put(note: YapNote) {
        val old = find(note.id)
        if (old == note || old == null && note.isBlank) return
        set(_notes.value.filterNot { it.id == note.id } + note)
    }

    fun remove(id: String): YapNote? {
        val note = find(id) ?: return null
        set(_notes.value - note)
        return note
    }

    /** The paper for the next note: one of the theme's, and not the same as the last one's. */
    fun nextPaper(): Int = ((_notes.value.maxByOrNull { it.createdAtMillis }?.paper ?: -1) + 1) % YapNote.THEME_PAPERS

    private fun set(notes: List<YapNote>) {
        _notes.value = notes.sortedWith(ORDER)
        saving?.cancel()
        saving = scope.launch(Dispatchers.IO) {
            // Typing changes a note several times a second.
            delay(400)
            write()
        }
    }

    /** Writes what's waiting now, for when the keyboard or the app goes away. */
    fun flush() {
        if (saving?.isActive != true) return
        saving?.cancel()
        saving = scope.launch(Dispatchers.IO) { write() }
    }

    @Synchronized
    private fun write() {
        runCatching {
            file.parentFile?.mkdirs()
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(json.encodeToString(list, _notes.value))
            check(tmp.renameTo(file)) { "couldn't replace ${file.name}" }
        }.onFailure { Log.e("YapNotes", "notes not saved", it) }
    }

    private fun read(): List<YapNote> {
        if (!file.exists()) return emptyList()
        return runCatching { json.decodeFromString(list, file.readText()).sortedWith(ORDER) }.getOrElse {
            // Never write over notes that couldn't be read.
            Log.e("YapNotes", "notes unreadable, set aside", it)
            file.renameTo(File(file.parentFile, "notes-unreadable-${System.currentTimeMillis()}.json"))
            emptyList()
        }
    }

    private companion object {
        val ORDER = compareByDescending<YapNote> { it.pinned }.thenByDescending { it.updatedAtMillis }
    }
}
