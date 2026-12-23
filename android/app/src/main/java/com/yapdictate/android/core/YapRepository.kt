package com.yapdictate.android.core

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.File

/**
 * Shared local JSON repository accessed directly by the main Compose app, YapKeyboard IME,
 * Ambient foreground service, and Glance widgets — all running inside one process on Android!
 *
 * The keyboard and the app write from the main thread while a sync with the Mac is merged on
 * another. Every change is read, made and written to disk under one [lock], so none is lost to
 * another made at the same moment, and what's on disk is what was changed last.
 */
class YapRepository internal constructor(private val dir: File, private val now: () -> Long = System::currentTimeMillis) {

    constructor(context: Context) : this(File(context.applicationContext.filesDir, "yap_store"))

    init { dir.mkdirs() }

    /** Held for every change. Reentrant, so one change may be part of another. */
    private val lock = Any()
    private val json = Json {
        prettyPrint = false
        ignoreUnknownKeys = true
        // An unknown theme or mode falls back to its default instead of discarding every setting.
        coerceInputValues = true
        encodeDefaults = true
    }

    private val historyFile = File(dir, "history.json")
    private val turnsFile = File(dir, "turns.json")
    private val bookmarksFile = File(dir, "bookmarks.json")
    private val settingsFile = File(dir, "settings.json")
    private val syncFile = File(dir, "sync.json")
    private val clipboardFile = File(dir, "clipboard.json")

    private val _history = MutableStateFlow(readJson<List<YapDictationItem>>(historyFile) ?: emptyList())
    val history: StateFlow<List<YapDictationItem>> = _history.asStateFlow()

    private val _clipboardHistory = MutableStateFlow(readJson<List<YapClipboardItem>>(clipboardFile) ?: emptyList())
    val clipboardHistory: StateFlow<List<YapClipboardItem>> = _clipboardHistory.asStateFlow()

    private val _turns = MutableStateFlow(readJson<List<YapTranscriptTurn>>(turnsFile) ?: emptyList())
    val turns: StateFlow<List<YapTranscriptTurn>> = _turns.asStateFlow()

    private val _bookmarks = MutableStateFlow(readJson<List<YapMomentBookmark>>(bookmarksFile) ?: emptyList())
    val bookmarks: StateFlow<List<YapMomentBookmark>> = _bookmarks.asStateFlow()

    private val _settings = MutableStateFlow(readJson<YapSettings>(settingsFile) ?: YapSettings())
    val settings: StateFlow<YapSettings> = _settings.asStateFlow()

    private val _syncState = MutableStateFlow(readJson<YapSyncState>(syncFile) ?: YapSyncState())
    val syncState: StateFlow<YapSyncState> = _syncState.asStateFlow()

    // What ran out, or shouldn't have been kept by an earlier version, goes before anyone sees it.
    init { purgeClipboard(alsoSecrets = true) }

    private val _isAmbientListening = MutableStateFlow(false)
    val isAmbientListening: StateFlow<Boolean> = _isAmbientListening.asStateFlow()

    private val _isAmbientPaused = MutableStateFlow(false)
    /** Capture is on but the phone is face down, so the mic is off. */
    val isAmbientPaused: StateFlow<Boolean> = _isAmbientPaused.asStateFlow()

    fun setAmbientPaused(paused: Boolean) {
        _isAmbientPaused.value = paused
    }

    private val _activeMeetingStartedAt = MutableStateFlow<Long?>(null)
    val activeMeetingStartedAt: StateFlow<Long?> = _activeMeetingStartedAt.asStateFlow()

    private val _ambientLiveText = MutableStateFlow("")
    val ambientLiveText: StateFlow<String> = _ambientLiveText.asStateFlow()

    private val _ambientAudioLevel = MutableStateFlow(0f)
    val ambientAudioLevel: StateFlow<Float> = _ambientAudioLevel.asStateFlow()

    /** How often Privacy Lock has been turned on: a capture from before the last time is over for good. */
    private var timesLocked = 0L

    /** Permission to capture from here on, or null while Privacy Lock is on. */
    fun openCapture(): CapturePass? = synchronized(lock) {
        val since = timesLocked
        if (_settings.value.privacyLockEnabled) null
        else CapturePass(lock) { !_settings.value.privacyLockEnabled && timesLocked == since }
    }

    /** You're in a meeting right now, and Privacy Lock is off: the only time another phone is told anything. */
    val isMeetingOpen: Boolean
        get() = _isAmbientListening.value && _activeMeetingStartedAt.value != null && !_settings.value.privacyLockEnabled

    fun setAmbientState(listening: Boolean, meetingStartedAt: Long? = _activeMeetingStartedAt.value) {
        _isAmbientListening.value = listening
        _activeMeetingStartedAt.value = meetingStartedAt
    }

    fun updateAmbientLive(partial: String, level: Float) {
        _ambientLiveText.value = partial
        _ambientAudioLevel.value = level
    }

    fun formatDictation(raw: String): String {
        val s = _settings.value
        return YapTextFormatter.format(
            rawText = raw,
            config = s.formatting,
            vocabulary = s.activeVocabulary,
            snippets = s.activeSnippets
        )
    }

    fun addDictation(rawText: String, formattedText: String, source: YapDictationSource): YapDictationItem {
        val item = YapDictationItem(
            formattedText = formattedText,
            rawText = rawText,
            source = source
        )
        _history.change(historyFile) { (listOf(item) + it).take(200) }
        return item
    }

    fun updateDictation(id: String, transform: (YapDictationItem) -> YapDictationItem): YapDictationItem? {
        var updatedItem: YapDictationItem? = null
        _history.change(historyFile) { items ->
            items.map { if (it.id == id) transform(it).also { n -> updatedItem = n } else it }
        }
        return updatedItem
    }

    fun deleteDictation(id: String) = synchronized(lock) {
        // Noted first: a sync that comes in next must not bring it back.
        updateSyncState { it.copy(deletedDictationIds = (it.deletedDictationIds + id).distinct().takeLast(500)) }
        _history.change(historyFile) { items -> items.filterNot { it.id == id } }
        Unit
    }

    fun restoreDictation(item: YapDictationItem): Unit = synchronized(lock) {
        if (_history.value.any { it.id == item.id }) return
        _history.change(historyFile) { items -> (items + item).sortedByDescending { it.createdAtMillis }.take(200) }

        if (item.id in _syncState.value.deletedDictationIds) {
            updateSyncState { it.copy(deletedDictationIds = it.deletedDictationIds - item.id) }
        }
    }

    /**
     * Keep [rawText], copied at [copiedAt], in clipboard history. Null if it isn't something to
     * keep: a code, a card number or a password (see [ClipSecrets]), or a copy whose time is up.
     */
    fun recordClipboard(rawText: String, copiedAt: Long = now()): YapClipboardItem? {
        val text = rawText.trim()
        if (text.isEmpty() || text.length > 4_000 || ClipSecrets.isSecret(text)) return null
        return synchronized(lock) {
            val clips = _clipboardHistory.value
            val existing = clips.firstOrNull { it.text == text }
            val item = existing?.copy(createdAtMillis = maxOf(existing.createdAtMillis, copiedAt)) ?: YapClipboardItem(text = text, createdAtMillis = copiedAt)
            val kept = (listOf(item) + clips.filterNot { it.text == text }).filterNot { isOver(it) }
            setClipboard(kept.filter { it.pinned } + kept.filterNot { it.pinned }.sortedByDescending { it.createdAtMillis }.take(24))
            item.takeIf { it in kept }
        }
    }

    /**
     * The pin was all that kept an old clip, or one that Yap wouldn't keep today. Without it, it's
     * judged like any other, by when it was copied: over its time or a secret, and it's gone.
     */
    fun togglePinClipboard(id: String) = changeClipboard { clips ->
        clips.mapNotNull { clip ->
            when {
                clip.id != id -> clip
                !clip.pinned -> clip.copy(pinned = true)
                ClipSecrets.isSecret(clip.text) -> null
                else -> clip.copy(pinned = false)
            }
        }
    }

    fun deleteClipboard(id: String) = changeClipboard { clips -> clips.filterNot { it.id == id } }

    fun clearUnpinnedClipboard() = changeClipboard { clips -> clips.filter { it.pinned } }

    /** Pinned clips too. */
    fun clearClipboard() = changeClipboard { emptyList() }

    /** Takes what has run out off the disk. Cheap when there's nothing to do. */
    fun purgeClipboard() = purgeClipboard(alsoSecrets = false)

    private fun purgeClipboard(alsoSecrets: Boolean): Unit = synchronized(lock) {
        val clips = _clipboardHistory.value
        // One you pinned yourself is yours to keep or clear.
        val kept = clips.filterNot { isOver(it) || alsoSecrets && !it.pinned && ClipSecrets.isSecret(it.text) }
        if (kept.size != clips.size) setClipboard(kept)
    }

    private fun isOver(clip: YapClipboardItem): Boolean {
        val s = _settings.value
        if (clip.pinned && !s.clipboardPinsExpire) return false
        val age = now() - clip.createdAtMillis
        // From the future means the clock was wrong, and its real age can't be told.
        return age >= s.clipboardKeep.millis || age < -CLOCK_SLACK_MS
    }

    private fun changeClipboard(transform: (List<YapClipboardItem>) -> List<YapClipboardItem>): Unit = synchronized(lock) {
        setClipboard(transform(_clipboardHistory.value).filterNot { isOver(it) })
    }

    private fun setClipboard(clips: List<YapClipboardItem>) {
        _clipboardHistory.change(clipboardFile) {
            clips.sortedWith(compareByDescending<YapClipboardItem> { it.pinned }.thenByDescending { it.createdAtMillis })
        }
    }

    fun addTurn(
        text: String,
        speaker: String = "You",
        source: YapTurnSource = if (_activeMeetingStartedAt.value != null) YapTurnSource.MEETING else YapTurnSource.AMBIENT,
        tags: List<YapSoundTag> = inferTags(text),
        timestampMillis: Long = System.currentTimeMillis(),
        speakerKey: String? = null,
    ): YapTranscriptTurn {
        val turn = YapTranscriptTurn(
            speaker = speaker,
            text = text,
            source = source,
            soundTags = tags,
            timestampMillis = timestampMillis,
            speakerKey = speakerKey,
        )
        _turns.change(turnsFile) { turns -> (turns + turn).sortedBy { it.timestampMillis }.takeLast(500) }
        return turn
    }

    fun updateTurn(id: String, transform: (YapTranscriptTurn) -> YapTranscriptTurn) {
        _turns.change(turnsFile) { turns -> turns.map { if (it.id == id) transform(it) else it } }
    }

    fun addBookmark(note: String = ""): YapMomentBookmark {
        val meetingStart = _activeMeetingStartedAt.value
        val now = System.currentTimeMillis()
        val offsetSec = if (meetingStart != null) ((now - meetingStart) / 1000L).toInt().coerceAtLeast(0) else 0
        val source = if (meetingStart != null) YapTurnSource.MEETING else YapTurnSource.AMBIENT
        val bm = YapMomentBookmark(
            timestampMillis = now,
            offsetSeconds = offsetSec,
            source = source,
            note = note
        )
        _bookmarks.change(bookmarksFile) { (it + bm).takeLast(200) }
        return bm
    }

    /** Rename a voice everywhere it appears (by cluster key, or by its old label for older turns). */
    fun renameSpeaker(key: String?, oldName: String, newName: String) {
        _turns.change(turnsFile) { turns ->
            turns.map { if ((key != null && it.speakerKey == key) || (key == null && it.speaker == oldName)) it.copy(speaker = newName) else it }
        }
    }

    /** Two voice clusters turned out to be one person: relabel the absorbed one's turns. */
    fun mergeSpeakers(fromKeys: List<String>, toKey: String, toName: String) {
        if (fromKeys.isEmpty()) return
        val keys = fromKeys.toSet()
        _turns.change(turnsFile) { turns ->
            turns.map { if (it.speakerKey in keys || it.speakerKey == toKey) it.copy(speakerKey = toKey, speaker = toName) else it }
        }
    }

    fun clearTimeline(): Unit = synchronized(lock) {
        _turns.change(turnsFile) { emptyList() }
        _bookmarks.change(bookmarksFile) { emptyList() }
    }

    fun seedSampleConversation() {
        val now = System.currentTimeMillis()
        val sample = listOf(
            YapTranscriptTurn(
                speaker = "Alex",
                text = "Should we ship the Material 3 Expressive keyboard and Glance widgets together for Android?",
                timestampMillis = now - 360_000L,
                source = YapTurnSource.MEETING,
                soundTags = listOf(YapSoundTag.QUESTION)
            ),
            YapTranscriptTurn(
                speaker = "Sam",
                text = "Yes, let's build both natively on the Pixel 9 Pro and hook straight into the Mac Sync protocol.",
                timestampMillis = now - 280_000L,
                source = YapTurnSource.MEETING,
                soundTags = listOf(YapSoundTag.DECISION)
            ),
            YapTranscriptTurn(
                speaker = "Alex",
                text = "Awesome — make sure Auto-Paste to Mac works from the Quick Dictate widget and the keyboard too.",
                timestampMillis = now - 160_000L,
                source = YapTurnSource.MEETING,
                soundTags = listOf(YapSoundTag.ACTION_ITEM)
            ),
            YapTranscriptTurn(
                speaker = "Sam",
                text = "Done, we'll also add a Quick Settings tile and real-time audio waveform feedback.",
                timestampMillis = now - 60_000L,
                source = YapTurnSource.MEETING,
                soundTags = listOf(YapSoundTag.FOCUS)
            )
        )
        _turns.change(turnsFile) { turns -> (turns + sample).sortedBy { it.timestampMillis }.takeLast(500) }
    }

    fun updateSettings(transform: (YapSettings) -> YapSettings): Unit = synchronized(lock) {
        val kept = _settings.value.run { clipboardKeep to clipboardPinsExpire }
        val wasLocked = _settings.value.privacyLockEnabled
        // Counted before anyone watching the settings hears of it.
        _settings.change(settingsFile) { old -> transform(old).also { if (it.privacyLockEnabled && !wasLocked) timesLocked++ } }
        if (_settings.value.run { clipboardKeep to clipboardPinsExpire } != kept) purgeClipboard()
    }

    fun updateSyncState(transform: (YapSyncState) -> YapSyncState) {
        _syncState.change(syncFile, transform)
    }

    /** The pairing with [token] is encrypted from now on. False if that couldn't be written down. */
    fun keepSealed(token: String, keyName: String): Boolean = synchronized(lock) {
        updateSyncState { if (it.token == token) it.copy(sealedKey = keyName) else it }
        val saved = readJson<YapSyncState>(syncFile) ?: return false
        saved.token != token || saved.sealedKey == keyName
    }

    /** All of it in one go: nothing you change meanwhile falls between the parts. */
    fun mergeSyncResponse(response: YapSyncResponse): Unit = synchronized(lock) {
        val deletedIds = _syncState.value.deletedDictationIds.toSet()

        // 1. Union dictations by ID
        val dictMap = _history.value.associateBy { it.id }.toMutableMap()
        for (remote in response.dictations) {
            if (remote.id in deletedIds) continue
            if (!dictMap.containsKey(remote.id)) {
                dictMap[remote.id] = YapDictationItem(
                    id = remote.id,
                    formattedText = remote.text,
                    rawText = remote.rawText.ifBlank { remote.text },
                    createdAtMillis = (remote.createdAt * 1000.0).toLong(),
                    source = YapDictationSource.fromWire(remote.source),
                    wordCount = remote.wordCount.takeIf { it > 0 } ?: YapDictationItem.countWords(remote.text)
                )
            }
        }
        val mergedHistory = dictMap.values.sortedByDescending { it.createdAtMillis }.take(200)
        _history.change(historyFile) { mergedHistory }

        // 2. Union ambient turns by ID
        val turnMap = _turns.value.associateBy { it.id }.toMutableMap()
        for (remote in response.ambientTurns) {
            if (!turnMap.containsKey(remote.id)) {
                turnMap[remote.id] = YapTranscriptTurn(
                    id = remote.id,
                    speaker = remote.speaker,
                    text = remote.text,
                    timestampMillis = (remote.timestamp * 1000.0).toLong(),
                    source = YapTurnSource.fromWire(remote.source),
                    soundTags = inferTags(remote.text)
                )
            }
        }
        val mergedTurns = turnMap.values.sortedBy { it.timestampMillis }.takeLast(500)
        _turns.change(turnsFile) { mergedTurns }

        // 3. Last-write-wins vocabulary & snippets
        updateSettings { current ->
            val vocabMap = current.vocabulary.associateBy { it.id }.toMutableMap()
            for (rv in response.vocabulary) {
                val local = vocabMap[rv.id]
                if (local == null || rv.updatedAt >= local.updatedAtSeconds) {
                    vocabMap[rv.id] = YapVocabularyEntry(
                        id = rv.id,
                        spokenForm = rv.spoken,
                        replacement = rv.replacement,
                        updatedAtSeconds = rv.updatedAt,
                        isDeleted = rv.deleted
                    )
                }
            }

            val snipMap = current.snippets.associateBy { it.id }.toMutableMap()
            for (rs in response.snippets) {
                val local = snipMap[rs.id]
                if (local == null || rs.updatedAt >= local.updatedAtSeconds) {
                    snipMap[rs.id] = YapSnippet(
                        id = rs.id,
                        trigger = rs.trigger,
                        expansion = rs.expansion,
                        updatedAtSeconds = rs.updatedAt,
                        isDeleted = rs.deleted
                    )
                }
            }

            current.copy(
                vocabulary = vocabMap.values.toList(),
                snippets = snipMap.values.toList()
            )
        }

        updateSyncState {
            it.copy(
                macName = response.macName.ifBlank { it.macName },
                lastSyncedAtSeconds = if (response.serverTime > 0) response.serverTime else System.currentTimeMillis() / 1000.0,
                lastErrorMessage = null
            )
        }
    }

    private fun inferTags(text: String): List<YapSoundTag> {
        val lower = text.lowercase()
        val tags = mutableListOf<YapSoundTag>()
        if (lower.contains("decided") || lower.contains("let's go with") || lower.contains("agreed")) {
            tags.add(YapSoundTag.DECISION)
        }
        if (lower.contains("todo") || lower.contains("need to") || lower.contains("make sure") || lower.contains("action")) {
            tags.add(YapSoundTag.ACTION_ITEM)
        }
        if (text.contains("?")) {
            tags.add(YapSoundTag.QUESTION)
        }
        return tags
    }

    /** The one way anything here changes: from what it is now, under the lock, and onto the disk. */
    private inline fun <reified T> MutableStateFlow<T>.change(file: File, transform: (T) -> T) {
        synchronized(lock) {
            val updated = transform(value)
            value = updated
            writeJson(file, updated)
        }
    }

    private inline fun <reified T> readJson(file: File): T? {
        if (!file.exists()) return null
        return runCatching { json.decodeFromString<T>(file.readText()) }.getOrNull()
    }

    private inline fun <reified T> writeJson(file: File, value: T) {
        runCatching {
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(json.encodeToString(value))
            tmp.renameTo(file)
        }
    }

    companion object {
        /** How often expired clips are looked for while Yap is running. */
        const val CLIPBOARD_SWEEP_MS = 10 * 60_000L
        private const val CLOCK_SLACK_MS = 60_000L
    }
}
