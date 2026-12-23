package com.yapdictate.android.ime

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.inputmethodservice.InputMethodService
import android.text.InputType
import android.util.Log
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.platform.ViewCompositionStrategy
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.savedstate.SavedStateRegistry
import androidx.savedstate.SavedStateRegistryController
import androidx.savedstate.SavedStateRegistryOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner
import com.yapdictate.android.MainActivity
import com.yapdictate.android.gestures.YapGestures
import com.yapdictate.android.core.NoteText
import com.yapdictate.android.core.YapDictationSource
import com.yapdictate.android.core.YapNote
import com.yapdictate.android.notes.NoteEditing
import com.yapdictate.android.notes.NotesDesk
import com.yapdictate.android.speech.DictationState
import com.yapdictate.android.speech.SpeechPolicy
import com.yapdictate.android.speech.YapSpeechEngine
import com.yapdictate.android.ui.theme.YapTheme
import com.yapdictate.android.ui.theme.isDark
import com.yapdictate.android.yap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.withContext
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

enum class KeyboardPage { Letters, Symbols, MoreSymbols }
enum class ShiftState { Off, Once, Locked }
enum class KeyboardDrawer { None, Emoji, Clipboard, Notes, Snippets, CatchUp }

/** One slot in the suggestion strip. [literal] = "keep exactly what I typed". */
data class Suggestion(val text: String, val emphasized: Boolean = false, val literal: Boolean = false)

enum class StripKind { Completion, Prediction, Glide, Polish }

data class SuggestionStrip(
    val kind: StripKind,
    val slots: List<Suggestion?>,
    /** All decoded words for a glide, best first, so alternates can be swapped in. */
    val glideWords: List<String> = emptyList(),
)

/** A Gemini Nano proofread of the dictation just inserted, offered as a one-tap swap. */
data class PendingPolish(val dictationId: String, val from: String, val to: String)

private const val TAG = "YapIME"
/** Two people kissing, each with a skin tone, is 15 chars; a run of flags needs an even number of them. */
private const val LONGEST_EMOJI = 32

class YapInputMethodService : InputMethodService(), LifecycleOwner, SavedStateRegistryOwner {

    private val lifecycleRegistry = LifecycleRegistry(this)
    private val savedStateController = SavedStateRegistryController.create(this)
    override val lifecycle: Lifecycle get() = lifecycleRegistry
    override val savedStateRegistry: SavedStateRegistry get() = savedStateController.savedStateRegistry

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    lateinit var speech: YapSpeechEngine
        private set

    var page by mutableStateOf(KeyboardPage.Letters)
    var shift by mutableStateOf(ShiftState.Once)
    /** What the keyboard looks like. What it may do is up to [editor], which knows when it's over. */
    var field by mutableStateOf(FieldInfo())
        private set
    private val editors = EditorSessions(scope) { currentInputConnection }
    /** The field being typed into, and all that may be done with what's typed, swiped or said there. */
    val editor: EditorSession get() = editors.current
    var voiceMode by mutableStateOf(false)
        private set
    var drawer by mutableStateOf(KeyboardDrawer.None)
        private set
    private var emojiSearch by mutableStateOf<String?>(null)
    /** What's been typed to find an emoji. While it isn't null the keys write here, not in the app. */
    val emojiQuery: String? get() = emojiSearch.takeIf { drawer == KeyboardDrawer.Emoji }

    /** Height in px of the system navigation strip under the keyboard (gesture bar / IME switcher). */
    var bottomInsetPx by androidx.compose.runtime.mutableIntStateOf(0)
        private set

    /** Counts openings, so per-opening moments (like showing your last copy) can restart. */
    var timesShown by androidx.compose.runtime.mutableIntStateOf(0)
        private set

    var strip by mutableStateOf<SuggestionStrip?>(null)
        private set

    // ---- a note over the app: see NoteCard ----

    val desk by lazy { NotesDesk(yap.notes) }
    var noteOpen by mutableStateOf(false)
        private set
    /** On its way out; [noteGone] follows. */
    var noteLeaving by mutableStateOf(false)
        private set
    /** The page to start on; it follows along, for when the keyboard is laid out again. */
    var firstNote = 0
    /** A page to go to. */
    var noteAsked by mutableStateOf<String?>(null)
    /** The note in front, for what isn't typing. */
    var noteWritten: NoteEditing? = null
    var noteHeight = NoteUsual
    /** Room over the keyboard for the note to be pulled up into: what the screen has left, up to [NoteSpace]. */
    val noteSpace: Dp get() {
        val screen = resources.configuration.screenHeightDp
        // The system's strips, below the keyboard and at the top of the screen.
        val strips = (bottomInsetPx + systemSize("status_bar_height")) / resources.displayMetrics.density
        return (screen - keyboardHeight(screen).value - NoteHeadroomDp - strips).coerceIn(NoteTight.value, NoteSpace.value).dp
    }
    /** Thrown away while the card is up: deleting one slides the next under your finger, so all can be had back. */
    var notesRemoved by mutableStateOf<List<YapNote>>(emptyList())
        private set
    private var noteInput: Pair<InputConnection, EditorInfo>? = null

    /** Everything that types, corrects, deletes or dictates goes through here: into the note, while there is one. */
    override fun getCurrentInputConnection(): InputConnection? = noteInput?.first ?: super.getCurrentInputConnection()
    override fun getCurrentInputEditorInfo(): EditorInfo? = noteInput?.second ?: super.getCurrentInputEditorInfo()

    fun toggleNote() {
        yap.haptics.lightClick()
        if (noteOpen) return closeNote()
        firstNote = desk.lay()
        noteLeaving = false
        noteOpen = true
    }

    fun closeNote() {
        if (noteOpen) noteLeaving = true
    }

    /** The card has left the screen: write the notes down and give the app its keyboard back. */
    fun noteGone() {
        noteOpen = false
        noteLeaving = false
        noteWritten = null
        noteAsked = null
        notesRemoved = emptyList()
        if (drawer == KeyboardDrawer.Notes) drawer = KeyboardDrawer.None
        desk.clear()
    }

    fun writeInNote(connection: InputConnection, info: EditorInfo) {
        leaveField()
        noteInput = connection to info
        enterField(info)
    }

    fun leaveNote(connection: InputConnection) {
        if (noteInput?.first !== connection) return
        leaveField()
        noteInput = null
        super.getCurrentInputEditorInfo()?.let(::enterField)
    }

    /** The cursor in the note moved, by whatever means. */
    fun onNoteCursor(start: Int, end: Int) {
        if (noteInput != null) cursorMoved(end)
    }

    /** The system asks where touches go only when the layout changes. */
    fun noteSized() = window.window?.decorView?.requestLayout()

    fun pickNote(id: String?) {
        yap.haptics.lightClick()
        noteAsked = id
        closeDrawer()
    }

    fun deleteNote(id: String) {
        yap.haptics.play(com.yapdictate.android.service.YapHaptic.UNDO)
        notesRemoved += desk.remove(id) ?: return
    }

    fun undoDeleteNote() {
        notesRemoved.asReversed().forEach(desk::putBack)
        notesRemoved = emptyList()
        yap.haptics.play(com.yapdictate.android.service.YapHaptic.SPARKLE)
    }

    /** The note's words into the field underneath, as if you'd typed them there. */
    fun sendNote() {
        val text = noteWritten?.text?.text?.toString()?.trim().orEmpty()
        val app = super.getCurrentInputConnection()
        if (text.isEmpty() || app == null) return yap.haptics.play(com.yapdictate.android.service.YapHaptic.WOBBLE)
        val before = app.getTextBeforeCursor(1, 0)?.toString().orEmpty()
        app.commitText(if (before.isEmpty() || before.last().isWhitespace()) text else " $text", 1)
        yap.haptics.dictationLanded()
        closeNote()
    }

    fun openNoteInApp() {
        val note = noteWritten ?: return
        yap.haptics.lightClick()
        desk.keep(note.id)
        yap.notes.flush()
        startActivity(
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK).putExtra(MainActivity.EXTRA_NOTE, note.id)
        )
        closeNote()
    }

    private var lastSpaceAt = 0L
    private var composingLive = false
        set(value) {
            field = value
            noteWritten?.speaking = value
        }
    private var lastLiveText = ""

    /** (what you typed, what it became, separator) — one backspace undoes it. */
    private var lastAutocorrect: Triple<String, String, String>? = null
    /** Word just produced by a glide; a space is added automatically before the next word. */
    private var lastGlide: String? = null
    private var phantomSpace = false
    private var suggestJob: Job? = null
    /** Last suggestion result, reused on space so autocorrect never recomputes on the hot path. */
    private var lastSuggest: SuggestResult? = null
    /** After a plain letter the caps state is already known — skip the IPC round-trip. */
    private var skipShiftCheck = false
    private var pendingPolish: PendingPolish? = null
    /** The dictation going on, if any, and the field it's for. */
    private var dictation: DictationTicket? = null

    private val settings get() = yap.repository.settings.value
    val glideEnabled: Boolean get() = settings.keyboardGlideTyping && this.field.allowGlide && YapWords.canGlide && editor.isCurrent

    override fun onCreate() {
        super.onCreate()
        savedStateController.performRestore(null)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_CREATE)
        speech = YapSpeechEngine(this, policy = { SpeechPolicy.of(yap.repository.settings.value, privateField = !editor.mayUseCloud) }, tag = "keyboard", mac = yap.macCompute)
        scope.launch { speech.state.collect(::onSpeechState) }
        scope.launch {
            yap.repository.settings.map { s -> s.activeVocabulary.map { it.replacement } }.distinctUntilChanged()
                .collect(YapWords::useVocabulary)
        }
        scope.launch { EmojiCatalog.load(this@YapInputMethodService) }
        scope.launch {
            YapWords.load(this@YapInputMethodService)
            refreshSuggestions()
            // Build the suggestion's font weights ahead of the first word.
            withContext(Dispatchers.Default) { for (w in 100..1000 step 20) FlexPaints.at(w.toFloat()) }
        }
    }

    override fun onCreateInputView(): View {
        window.window?.let {
            androidx.core.view.WindowCompat.setDecorFitsSystemWindows(it, false)
            it.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(android.graphics.Color.TRANSPARENT))
        }
        window.window?.decorView?.let {
            it.setViewTreeLifecycleOwner(this)
            it.setViewTreeSavedStateRegistryOwner(this)
        }
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_START)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_RESUME)
        return ComposeView(this).apply {
            setViewTreeLifecycleOwner(this@YapInputMethodService)
            setViewTreeSavedStateRegistryOwner(this@YapInputMethodService)
            setViewCompositionStrategy(ViewCompositionStrategy.DisposeOnDetachedFromWindow)
            androidx.core.view.ViewCompat.setOnApplyWindowInsetsListener(this) { _, insets ->
                val nav = insets.getInsets(
                    androidx.core.view.WindowInsetsCompat.Type.navigationBars() or
                        androidx.core.view.WindowInsetsCompat.Type.tappableElement()
                ).bottom
                bottomInsetPx = if (nav > 0) nav else systemSize("navigation_bar_frame_height")
                android.util.Log.d("YapIME", "bottom inset nav=$nav applied=$bottomInsetPx")
                insets
            }
            bottomInsetPx = systemSize("navigation_bar_frame_height")
            setContent {
                val settings by yap.repository.settings.collectAsState()
                YapTheme(settings.look) {
                    // Android draws the hide and switch-keyboard buttons on top of us: keep them legible.
                    val dark = settings.look.isDark()
                    androidx.compose.runtime.LaunchedEffect(dark) {
                        window.window?.let {
                            androidx.core.view.WindowCompat.getInsetsController(it, it.decorView).isAppearanceLightNavigationBars = !dark
                        }
                    }
                    YapKeyboard(this@YapInputMethodService)
                }
            }
        }
    }

    /** Raise to talk in any app: dictates into the field you're in, inserts when lowered. */
    private val gestures = object : YapGestures.Target {
        override fun onRaised(): Boolean {
            if (voiceMode || !editor.mayDictate || !hasMicPermission()) return false
            startVoice()
            return voiceMode
        }
        override fun onLowered(heardNothing: Boolean) {
            if (heardNothing) cancelVoice() else if (speech.isActive) stopVoice()
        }
        override fun heardAnything(): Boolean = lastLiveText.isNotBlank()
    }

    override fun onWindowShown() {
        super.onWindowShown()
        timesShown++
        keepMacFresh?.cancel()
        keepMacFresh = scope.launch {
            while (true) {
                yap.macCompute.check()
                delay(com.yapdictate.android.core.YapMacCompute.KEEP_FRESH_MS)
            }
        }
        yap.gestures.attach(gestures, YapGestures.PRIORITY_KEYBOARD)
    }

    private var keepMacFresh: Job? = null

    override fun onWindowHidden() {
        keepMacFresh?.cancel()
        yap.gestures.detach(gestures)
        super.onWindowHidden()
    }

    /**
     * The first word of any change of field, whether or not the keyboard is on screen. The app
     * starting the same field over counts: it may have made it a private one.
     */
    override fun onStartInput(info: EditorInfo?, restarting: Boolean) {
        super.onStartInput(info, restarting)
        if (info != null) yap.clipboard.entered(info.inputType, info.imeOptions)
        // A note has its own connection, and whatever the app does with its field is none of its business.
        if (noteInput != null) return
        leaveField()
        if (info != null) enterField(info)
    }

    override fun onStartInputView(info: EditorInfo, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        // The app may start its field over at any time; the note goes on. Another field means you've left it.
        if (noteInput != null && restarting) return
        leaveField()
        if (noteOpen && !restarting) {
            noteInput = null
            noteGone()
        }
        // Before the clipboard is looked at: what's first seen from a private field isn't kept.
        yap.clipboard.entered(info.inputType, info.imeOptions)
        if (!restarting) {
            voiceMode = false
            drawer = KeyboardDrawer.None
            yap.clipboard.refreshFromSystem()
            // Settle any newly learned reachability weights cleanly between sessions (never mid-word).
            if (settings.keyboardAdaptiveMode != com.yapdictate.android.core.AdaptiveKeyMode.OFF) {
                YapKeyReachability.commitSessionLayout(immediate = false)
            }
        }
        enterField(info)
    }

    /**
     * Everything begun in the field so far ends here: dictation, with whatever it recorded, the
     * swipe being worked out, suggestions, and what's remembered of the last few words. None of it
     * is for the next field, and the connection may already lead there, so nothing is written.
     */
    private fun leaveField() {
        editors.leave()
        suggestJob = null
        dictation = null
        val wasComposing = composingLive
        composingLive = false
        lastLiveText = ""
        if (speech.isActive) speech.cancel() else speech.reset()
        voiceMode = false
        strip = null
        pendingPolish = null
        lastSuggest = null
        lastAutocorrect = null
        lastGlide = null
        phantomSpace = false
        scrubAnchor = -1
        // The app may still have the words marked as unfinished, and the next key would replace them.
        if (wasComposing) currentInputConnection?.finishComposingText()
    }

    /** What's typed goes into a field like [info] from here on. */
    private fun enterField(info: EditorInfo) {
        reportedCursor = info.initialSelEnd
        field = describeField(info.inputType, info.imeOptions)
        editors.enter(field)
        page = if (field.isNumeric) KeyboardPage.Symbols else KeyboardPage.Letters
        shift = ShiftState.Off
        updateAutoShift()
        refreshSuggestions()
    }

    override fun onFinishInput() {
        super.onFinishInput()
        leaveField()
        drawer = KeyboardDrawer.None
        val ctx = applicationContext
        scope.launch(Dispatchers.IO) {
            YapWords.saveUser(ctx)
            EmojiHistory.save(ctx)
            YapKeyReachability.saveIfDirty()
        }
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        super.onFinishInputView(finishingInput)
        Log.d(TAG, "onFinishInputView active=${speech.isActive} live=${lastLiveText.length}")
        // The last moment this is still the field you spoke in: the words on screen in it stay.
        keepLiveTextAndStop()
        leaveField()
        if (noteOpen) {
            noteInput = null
            noteGone()
        }
        drawer = KeyboardDrawer.None
    }

    override fun onUpdateSelection(
        oldSelStart: Int, oldSelEnd: Int, newSelStart: Int, newSelEnd: Int,
        candidatesStart: Int, candidatesEnd: Int
    ) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        // The app's own cursor is no business of a note's.
        if (noteInput == null) cursorMoved(newSelEnd)
    }

    private fun cursorMoved(to: Int) {
        reportedCursor = to
        // A delete drag moves the selection on every step; shift and suggestions settle on release.
        if (composingLive || scrubbing) return
        if (shift != ShiftState.Locked && !skipShiftCheck) updateAutoShift()
        skipShiftCheck = false
        refreshSuggestions()
    }

    override fun onDestroy() {
        yap.gestures.detach(gestures)
        speech.destroy()
        scope.cancel()
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_DESTROY)
        super.onDestroy()
    }

    override fun onComputeInsets(outInsets: Insets) {
        super.onComputeInsets(outInsets)
        // Reserve transparent top headroom above the rounded keyboard card so top-row key popups
        // float cleanly over the app without clipping or pushing app content up.
        val density = resources.displayMetrics.density
        val room = if (noteOpen) noteSpace.value + NoteHeadroomDp else PopupHeadroomDp
        val keysTop = (room * density).toInt()
        // A note lies over the app, which keeps the room it had and has nothing to lay out again.
        outInsets.contentTopInsets = keysTop
        outInsets.visibleTopInsets = keysTop
        if (noteOpen) {
            val noteTop = keysTop - ((minOf(noteHeight, noteSpace - NoteGap) + NoteGap).value * density).toInt()
            outInsets.touchableInsets = Insets.TOUCHABLE_INSETS_REGION
            window.window?.decorView?.let { outInsets.touchableRegion.set(0, noteTop, it.width, it.height) }
        } else {
            outInsets.touchableInsets = Insets.TOUCHABLE_INSETS_CONTENT
        }
    }

    @android.annotation.SuppressLint("DiscouragedApi", "InternalInsetResource")
    private fun systemSize(name: String): Int {
        val id = resources.getIdentifier(name, "dimen", "android")
        return if (id > 0) resources.getDimensionPixelSize(id) else 0
    }

    // ---- typing ----

    fun haptic() = yap.haptics.keyPress()
    fun tick() = yap.haptics.keyTick()

    private fun isWordChar(c: Char) = c.isLetter() || c == '\''
    private val sentencePunct = ".,!?;:"

    /** The word right before the cursor and the word before that (if separated only by spaces). */
    private fun splitWord(before: String): Pair<String, String?> {
        val word = before.takeLastWhile(::isWordChar)
        val rest = before.dropLast(word.length)
        val prev = if (rest.endsWith(' ') && rest.isNotBlank()) {
            val trimmed = rest.trimEnd()
            if (trimmed.lastOrNull()?.let(::isWordChar) == true) trimmed.takeLastWhile(::isWordChar) else null
        } else null
        return word to prev
    }

    private fun textBefore(n: Int = 80): String =
        currentInputConnection?.getTextBeforeCursor(n, 0)?.toString().orEmpty()

    // Everything the keyboard learns from typing goes through these four, and only where the field allows it.

    private fun learn(word: String, prev: String?, boost: Int = 1) {
        if (editor.mayLearn) YapWords.learn(word, prev, boost)
    }

    private fun unlearn(word: String, prev: String?) {
        if (editor.mayLearn) YapWords.unlearn(word, prev)
    }

    private fun learnSwap(read: String, meant: String) {
        if (editor.mayLearn) YapWords.learnSwap(read, meant)
    }

    private fun learnText(text: String) {
        if (editor.mayLearn) YapWords.learnText(text)
    }

    /** Finish the word before the cursor (autocorrecting if needed), then commit [sep]. */
    private fun finishWord(sep: String) {
        val ic = currentInputConnection ?: return
        val (word, prev) = splitWord(textBefore())
        var finalWord = word
        lastAutocorrect = null
        if (word.isNotEmpty() && word != lastGlide && editor.maySuggest) {
            if (field.allowAutocorrect && settings.keyboardAutocorrect && YapWords.isReady) {
                val fix = (lastSuggest?.takeIf { it.typed == word } ?: YapWords.suggest(word)).autocorrect
                if (fix != null && fix != word) {
                    ic.deleteSurroundingText(word.length, 0)
                    ic.commitText(fix, 1)
                    finalWord = fix
                    lastAutocorrect = Triple(word, fix, sep)
                    // Only a real fix ticks — capitalising "i" or similar stays quiet.
                    if (!fix.equals(word, ignoreCase = true)) {
                        yap.haptics.play(com.yapdictate.android.service.YapHaptic.AUTOCORRECT)
                        if (settings.keyboardAdaptiveMode != com.yapdictate.android.core.AdaptiveKeyMode.OFF) {
                            YapKeyReachability.recordAutocorrect(word, fix)
                        }
                    }
                }
            }
            learn(finalWord, prev)
        }
        ic.commitText(sep, 1)
    }

    fun typeChar(c: String) {
        emojiQuery?.let { return searchEmoji(it + c) }
        val ic = currentInputConnection ?: return
        val ch = c.first()
        val out = if (shift != ShiftState.Off && page == KeyboardPage.Letters) c.uppercase() else c
        ic.beginBatchEdit()
        when {
            ch.isLetter() || ch == '\'' -> {
                if (phantomSpace) ic.commitText(" ", 1)
                lastAutocorrect = null
                ic.commitText(out, 1)
                skipShiftCheck = shift != ShiftState.Locked
            }
            ch in sentencePunct -> {
                // Punctuation ends a word: autocorrect it and attach the mark.
                val before = textBefore(1)
                if (before.lastOrNull()?.let(::isWordChar) == true) finishWord(out)
                else ic.commitText(out, 1)
            }
            else -> {
                lastAutocorrect = null
                ic.commitText(out, 1)
            }
        }
        ic.endBatchEdit()
        phantomSpace = false
        lastGlide = null
        if (shift == ShiftState.Once) shift = ShiftState.Off
        if (ch in ".!?") updateAutoShift()
    }

    fun space() {
        emojiQuery?.let { return searchEmoji("$it ".trimStart()) }
        val ic = currentInputConnection ?: return
        val now = System.currentTimeMillis()
        val before = textBefore(2)
        if (now - lastSpaceAt < 350 && before.length == 2 && before[1] == ' ' && before[0].isLetterOrDigit()) {
            // Double-space → ". "
            ic.deleteSurroundingText(1, 0)
            ic.commitText(". ", 1)
            lastSpaceAt = 0
            lastAutocorrect = null
        } else {
            ic.beginBatchEdit()
            finishWord(" ")
            ic.endBatchEdit()
            lastSpaceAt = now
        }
        phantomSpace = false
        lastGlide = null
        updateAutoShift()
    }

    /** [held] counts the deletes since delete was pressed: 0 for a tap, or the first of a hold. */
    fun backspace(held: Int = 0) {
        if (deletesFromSearch(held)) return
        val ic = currentInputConnection ?: return
        // Undo an autocorrect with a single backspace, and remember the word you meant.
        lastAutocorrect?.let { (original, corrected, sep) ->
            lastAutocorrect = null
            if (textBefore(corrected.length + sep.length) == corrected + sep) {
                ic.beginBatchEdit()
                ic.deleteSurroundingText(corrected.length + sep.length, 0)
                ic.commitText(original, 1)
                ic.endBatchEdit()
                yap.haptics.play(com.yapdictate.android.service.YapHaptic.UNDO)
                learn(original, null, boost = 3)
                return
            }
        }
        // Backspace right after a glide removes the whole glided word.
        lastGlide?.let { g ->
            lastGlide = null
            phantomSpace = false
            if (textBefore(g.length) == g) {
                unlearn(g, splitWord(textBefore()).second)
                ic.deleteSurroundingText(g.length, 0)
                updateAutoShift()
                return
            }
        }
        val selected = ic.getSelectedText(0)
        if (selected.isNullOrEmpty()) {
            if (editor.mayLearn && settings.keyboardAdaptiveMode != com.yapdictate.android.core.AdaptiveKeyMode.OFF) {
                YapKeyReachability.recordBackspace()
            }
        }
        if (!selected.isNullOrEmpty()) {
            ic.commitText("", 1)
        } else {
            val before = ic.getTextBeforeCursor(LONGEST_EMOJI, 0)?.toString()
            if (before.isNullOrEmpty()) {
                if (noteInput == null) sendDownUpKeyEvents(KeyEvent.KEYCODE_DEL)
            } else {
                ic.deleteSurroundingText(DeleteScrubber.lastCharacter(before), 0)
            }
        }
        updateAutoShift()
    }

    /**
     * While looking for an emoji, delete takes from the search. Once that's empty it's your text
     * again, but a hold that emptied it stops there instead of running on into your message.
     */
    private fun deletesFromSearch(held: Int): Boolean {
        val query = emojiQuery ?: return false
        if (held == 0) holdEmptiedSearch = false
        if (query.isEmpty()) return holdEmptiedSearch
        holdEmptiedSearch = true
        searchEmoji(query.dropLast(1))
        return true
    }

    private var holdEmptiedSearch = false

    /** Long-hold backspace accelerates to deleting whole words. */
    fun deleteWord(held: Int = 0) {
        if (deletesFromSearch(held)) return
        val ic = currentInputConnection ?: return
        val before = ic.getTextBeforeCursor(64, 0)?.toString().orEmpty()
        if (before.isEmpty()) return
        val trimmed = before.trimEnd()
        val cut = trimmed.lastIndexOfAny(charArrayOf(' ', '\n')).let { if (it < 0) 0 else it + 1 }
        ic.deleteSurroundingText(before.length - cut, 0)
        lastAutocorrect = null
        lastGlide = null
        updateAutoShift()
    }

    // ---- swipe gestures ----

    /** Space-bar drag: nudge the cursor one character per step. */
    fun moveCursor(steps: Int) {
        if (steps == 0 || emojiQuery != null) return
        lastAutocorrect = null
        lastGlide = null
        phantomSpace = false
        // Key events never reach a window without the focus, which a keyboard's never has.
        if (noteInput != null) return noteWritten?.moveCursor(steps) ?: Unit
        val code = if (steps < 0) KeyEvent.KEYCODE_DPAD_LEFT else KeyEvent.KEYCODE_DPAD_RIGHT
        repeat(kotlin.math.abs(steps)) { sendDownUpKeyEvents(code) }
    }

    /** Cursor position when a delete drag began, or -1 when none is in progress. */
    private var scrubAnchor = -1
    private val scrubbing: Boolean get() = scrubAnchor >= 0
    /** Last cursor the app reported; used when the app can't answer getExtractedText. */
    private var reportedCursor = -1

    /** Start a delete drag at the cursor. Null when there's nothing to scrub (or text is already selected). */
    fun beginDeleteScrub(): String? {
        if (!emojiQuery.isNullOrEmpty()) return null
        val ic = currentInputConnection ?: return null
        if (!ic.getSelectedText(0).isNullOrEmpty()) return null
        val before = ic.getTextBeforeCursor(1_000, 0)?.toString().orEmpty()
        if (before.isEmpty()) return null
        val et = ic.getExtractedText(android.view.inputmethod.ExtractedTextRequest(), 0)
        val cursor = if (et != null && et.selectionEnd >= 0) et.startOffset + et.selectionEnd else reportedCursor
        if (cursor < before.length) return null
        scrubAnchor = cursor
        return before
    }

    /** Highlight the [length] characters before the cursor as what will be deleted on release. */
    fun previewDeleteScrub(length: Int) {
        if (scrubbing) currentInputConnection?.setSelection(scrubAnchor - length, scrubAnchor)
    }

    /** Finger lifted: delete exactly what was highlighted. */
    fun commitDeleteScrub(length: Int) = finishDeleteScrub(length)

    /** The gesture was interrupted: put the cursor back and delete nothing. */
    fun cancelDeleteScrub() = finishDeleteScrub(0)

    private fun finishDeleteScrub(length: Int) {
        val anchor = scrubAnchor
        if (anchor < 0) return
        scrubAnchor = -1
        currentInputConnection?.let { ic ->
            ic.beginBatchEdit()
            // commitText replaces a composing region in preference to the selection, so drop it first.
            ic.finishComposingText()
            ic.setSelection(anchor - length, anchor)
            if (length > 0) ic.commitText("", 1)
            ic.endBatchEdit()
        }
        lastAutocorrect = null
        lastGlide = null
        phantomSpace = false
        updateAutoShift()
        refreshSuggestions()
    }

    fun hideKeyboard() = requestHideSelf(0)

    // ---- suggestions ----

    fun refreshSuggestions() {
        if (emojiQuery != null) return
        suggestJob?.cancel()
        if (!editor.maySuggest || !settings.keyboardSuggestions || composingLive || voiceMode) {
            strip = null
            return
        }
        suggestJob = editor.launch { editor ->
            // Let any queued key events run first; during a burst only the last refresh survives.
            editor.still { kotlinx.coroutines.yield() }
            val before = textBefore()
            pendingPolish?.let { p ->
                if (before.endsWith(p.from + " ")) return@launch // keep the polish offer up
                pendingPolish = null
            }
            if (!YapWords.isReady) return@launch
            lastGlide?.let { g ->
                if (before.endsWith(g)) return@launch // keep the glide alternates up
                lastGlide = null
                phantomSpace = false
            }
            val (word, prev) = splitWord(before)
            val (found, next) = editor.still { withContext(Dispatchers.Default) {
                if (word.isEmpty()) {
                    null to predictionStrip(prev, wordBefore(before))
                } else {
                    val r = YapWords.suggest(word)
                    val c = r.candidates
                    val slots = when {
                        r.autocorrect != null -> listOf(
                            Suggestion(word, literal = true),
                            Suggestion(r.autocorrect, emphasized = true),
                            c.getOrNull(1)?.let(::Suggestion),
                        )
                        r.valid -> listOf(
                            c.getOrNull(0)?.let(::Suggestion),
                            Suggestion(word, emphasized = true),
                            c.getOrNull(1)?.let(::Suggestion),
                        )
                        // A lone letter: just offer the likeliest words.
                        word.length == 1 -> listOf(
                            c.getOrNull(1)?.let(::Suggestion),
                            c.getOrNull(0)?.let { Suggestion(it, emphasized = true) },
                            c.getOrNull(2)?.let(::Suggestion),
                        )
                        else -> listOf(
                            Suggestion(word, literal = true),
                            c.getOrNull(0)?.let(::Suggestion),
                            c.getOrNull(1)?.let(::Suggestion),
                        )
                    }
                    r to SuggestionStrip(StripKind.Completion, slots)
                }
            } }
            if (found != null) lastSuggest = found
            strip = next
        }
    }

    /** The likeliest next words, best in the middle. */
    private fun predictionStrip(prev: String?, earlier: String?): SuggestionStrip? =
        YapWords.predict(prev, earlier).takeIf { it.isNotEmpty() }?.let { p ->
            SuggestionStrip(StripKind.Prediction, listOf(p.getOrNull(1), p.getOrNull(0), p.getOrNull(2)).map { it?.let(::Suggestion) })
        }

    /** The word before the last finished word of [before]: "how" in "how are ". */
    private fun wordBefore(before: String): String? = splitWord(before.trimEnd()).second

    /**
     * Use suggestion [s], then go straight on to what probably comes next. The new guesses replace
     * the old ones at once, so tapping twice takes two words, never the same one again.
     */
    fun pickSuggestion(s: Suggestion) {
        val ic = currentInputConnection ?: return
        val current = strip ?: return
        yap.haptics.lightClick()
        val before = textBefore()
        ic.beginBatchEdit()
        when (current.kind) {
            StripKind.Polish -> {
                val p = pendingPolish
                if (p != null && before.endsWith(p.from + " ")) {
                    ic.deleteSurroundingText(p.from.length + 1, 0)
                    ic.commitText(p.to + " ", 1)
                    yap.repository.updateDictation(p.dictationId) {
                        it.copy(formattedText = p.to, wordCount = com.yapdictate.android.core.YapDictationItem.countWords(p.to), polished = true)
                    }
                    learnText(p.to)
                    yap.haptics.play(com.yapdictate.android.service.YapHaptic.SPARKLE)
                }
                pendingPolish = null
                strip = null
            }
            StripKind.Glide -> {
                val g = lastGlide
                if (g != null && before.endsWith(g)) {
                    val prev = splitWord(before).second
                    ic.deleteSurroundingText(g.length, 0)
                    ic.commitText(s.text + " ", 1)
                    lastGlide = null
                    phantomSpace = false
                    unlearn(g, prev)
                    learnSwap(g, s.text)
                    learn(s.text, prev, boost = 2)
                    strip = predictionStrip(s.text, prev)
                }
            }
            StripKind.Completion -> {
                val (word, prev) = splitWord(before)
                ic.deleteSurroundingText(word.length, 0)
                ic.commitText(s.text + " ", 1)
                learn(s.text, prev, boost = if (s.literal) 3 else 1)
                lastAutocorrect = null
                strip = predictionStrip(s.text, prev)
            }
            StripKind.Prediction -> {
                val needsSpace = before.isNotEmpty() && !before.last().isWhitespace()
                val prev = splitWord(if (needsSpace) "$before " else before).second
                ic.commitText((if (needsSpace) " " else "") + s.text + " ", 1)
                learn(s.text, prev)
                strip = predictionStrip(s.text, prev)
            }
        }
        ic.endBatchEdit()
        if (shift == ShiftState.Once) shift = ShiftState.Off
        updateAutoShift()
    }

    private fun glideStrip(words: List<String>, chosen: String): SuggestionStrip {
        val others = words.filter { it != chosen }
        return SuggestionStrip(
            StripKind.Glide,
            listOf(others.getOrNull(0)?.let(::Suggestion), Suggestion(chosen, emphasized = true), others.getOrNull(1)?.let(::Suggestion)),
            glideWords = words,
        )
    }

    /** Decode a glide trail (root coordinates) and type the best word, into [from]: the field it was begun in, or none. */
    fun commitGlide(trail: List<androidx.compose.ui.geometry.Offset>, centers: Map<Char, androidx.compose.ui.geometry.Offset>, from: EditorSession) {
        if (!from.isCurrent) return
        val shiftAtStart = shift
        // A swipe always starts a new word, so the one before it is whatever the text ends with.
        val previous = splitWord(textBefore() + " ").second
        val personal = from.mayLearn
        from.launch { editor ->
            val started = System.nanoTime()
            val words = editor.still { withContext(Dispatchers.Default) { YapWords.glide(trail, centers, previous, personal = personal) } }
            Log.d(TAG, "swipe: ${trail.size} points, ${words.size} words, ${(System.nanoTime() - started) / 1_000}us")
            if (words.isEmpty()) return@launch
            emojiQuery?.let { query ->
                searchEmoji((if (query.isEmpty() || query.endsWith(' ')) query else "$query ") + words[0])
                return@launch
            }
            val shaped = words.map {
                when (shiftAtStart) {
                    ShiftState.Locked -> it.uppercase()
                    ShiftState.Once -> it.replaceFirstChar { c -> c.uppercase() }
                    ShiftState.Off -> it
                }
            }.distinct()
            val ic = currentInputConnection ?: return@launch
            val before = textBefore()
            val (_, prev) = splitWord(before + " x")
            ic.beginBatchEdit()
            val last = before.lastOrNull()
            if (last != null && !last.isWhitespace() && last !in "([{\"'/@#") ic.commitText(" ", 1)
            ic.commitText(shaped[0], 1)
            ic.endBatchEdit()
            if (shift == ShiftState.Once) shift = ShiftState.Off
            lastAutocorrect = null
            lastGlide = shaped[0]
            phantomSpace = true
            learn(shaped[0], prev)
            strip = if (editor.maySuggest) glideStrip(shaped, shaped[0]) else null
            yap.haptics.lightClick()
        }
    }

    fun toggleShift() {
        if (shift == ShiftState.Once) yap.haptics.play(com.yapdictate.android.service.YapHaptic.CLUNK)
        shift = when (shift) {
            ShiftState.Off -> ShiftState.Once
            ShiftState.Once -> ShiftState.Locked
            ShiftState.Locked -> ShiftState.Off
        }
    }

    fun enter() {
        emojiQuery?.let { query ->
            // The best match, and straight back to typing.
            val best = EmojiCatalog.shared.value?.search(query, EmojiHistory.recent, limit = 1)?.firstOrNull() ?: return
            insertEmoji(best.inTone(EmojiHistory.tone))
            closeDrawer()
            return
        }
        val ic = currentInputConnection ?: return
        val info = currentInputEditorInfo
        val action = info?.imeOptions?.and(EditorInfo.IME_MASK_ACTION) ?: EditorInfo.IME_ACTION_NONE
        val noEnterAction = info != null && (info.imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION) != 0
        if (field.actionLabel != EnterAction.Newline && !noEnterAction) {
            ic.performEditorAction(action)
        } else {
            ic.commitText("\n", 1)
        }
        updateAutoShift()
    }

    fun insertText(text: String) {
        val ic = currentInputConnection ?: return
        val before = ic.getTextBeforeCursor(1, 0)?.toString().orEmpty()
        val prefix = if (before.isNotEmpty() && !before.last().isWhitespace()) " " else ""
        ic.commitText(prefix + text, 1)
        updateAutoShift()
    }

    fun switchKeyboard() {
        if (!switchToNextInputMethod(false)) {
            (getSystemService(INPUT_METHOD_SERVICE) as android.view.inputmethod.InputMethodManager)
                .showInputMethodPicker()
        }
    }

    fun canSwitchKeyboard(): Boolean = shouldOfferSwitchingToNextInputMethod()

    fun toggleDrawer(target: KeyboardDrawer) {
        yap.haptics.lightClick()
        if (target == KeyboardDrawer.Clipboard) yap.clipboard.refreshFromSystem()
        emojiSearch = null
        drawer = if (drawer == target) KeyboardDrawer.None else target
        if (drawer != KeyboardDrawer.None && voiceMode) exitVoiceMode()
    }

    fun closeDrawer() {
        drawer = KeyboardDrawer.None
        updateAutoShift()
        refreshSuggestions()
    }

    // ---- emoji ----

    /** Type [text] into the app. The drawer stays open: emoji rarely come alone. */
    fun insertEmoji(text: String) {
        val ic = currentInputConnection ?: return
        yap.haptics.keyPress()
        // After a swiped word the space is still owed.
        ic.commitText(if (phantomSpace) " $text" else text, 1)
        phantomSpace = false
        lastGlide = null
        lastAutocorrect = null
        if (editor.mayKeep) EmojiHistory.used(EmojiCatalog.shared.value?.find(text)?.text ?: text)
    }

    /** Look for an emoji by name: the letters come back, and write into the search. */
    fun searchEmoji(query: String = "") {
        if (emojiSearch == null) {
            yap.haptics.lightClick()
            page = KeyboardPage.Letters
            shift = ShiftState.Off
        }
        emojiSearch = query.lowercase().take(40)
    }

    fun closeEmojiSearch() {
        emojiSearch = null
        updateAutoShift()
    }

    fun pasteClip(text: String, consumeFresh: Boolean = true) {
        val ic = currentInputConnection ?: return
        yap.haptics.lightClick()
        val before = ic.getTextBeforeCursor(1, 0)?.toString().orEmpty()
        val prefix = if (before.isNotEmpty() && !before.last().isWhitespace() && !text.startsWith(" ")) " " else ""
        ic.commitText(prefix + text, 1)
        if (consumeFresh) yap.clipboard.consumeFresh()
        drawer = KeyboardDrawer.None
        updateAutoShift()
    }

    fun recordKeyTouch(letter: Char, touchRoot: androidx.compose.ui.geometry.Offset, bounds: androidx.compose.ui.geometry.Rect, from: EditorSession) {
        if (settings.keyboardAdaptiveMode == com.yapdictate.android.core.AdaptiveKeyMode.OFF) return
        if (!from.mayLearn) return
        YapKeyReachability.recordTap(letter, touchRoot, bounds)
    }

    fun openApp() {
        startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    // ---- voice ----

    fun hasMicPermission(): Boolean =
        ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    fun startVoice() {
        if (!editor.mayDictate) return
        if (!hasMicPermission()) {
            startActivity(
                Intent(this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    .putExtra(MainActivity.EXTRA_REQUEST_MIC, true)
            )
            return
        }
        voiceMode = true
        drawer = KeyboardDrawer.None
        yap.haptics.startListening()
        dictation = DictationTicket(editor)
        speech.start()
    }

    fun stopVoice() = speech.stop()

    fun cancelVoice() {
        Log.d(TAG, "cancelVoice (discard)")
        dictation = null
        speech.cancel()
        clearLiveComposing()
        voiceMode = false
    }

    /** Back to the keys. Anything already spoken stays in the field. */
    fun exitVoiceMode() {
        Log.d(TAG, "exitVoiceMode active=${speech.isActive}")
        keepLiveTextAndStop()
        speech.reset()
        voiceMode = false
    }

    /** Stop listening without throwing away words that are already in the field. */
    private fun keepLiveTextAndStop() {
        val spoken = lastLiveText
        Log.d(TAG, "keepLiveText composing=$composingLive spoken=${spoken.length} ic=${currentInputConnection != null}")
        val ticket = dictation
        dictation = null
        if (speech.isActive) speech.cancel()
        val kept = composingLive && spoken.isNotBlank() && ticket?.redeem { editor ->
            val item = yap.commitDictation(spoken, YapDictationSource.KEYBOARD, copyToClipboard = false, keep = editor.mayKeep)
            currentInputConnection?.let { ic ->
                ic.setComposingText(item?.formattedText ?: spoken, 1)
                ic.finishComposingText()
            }
            composingLive = false
            lastLiveText = ""
        } == true
        if (!kept) clearLiveComposing()
    }

    private fun onSpeechState(state: DictationState) {
        Log.d(TAG, "speech state ${state::class.simpleName}")
        // Only for the field it was started in. Late words, and any for a field since left, go nowhere.
        val ticket = dictation?.takeIf { it.isGood } ?: return
        when (state) {
            is DictationState.Listening -> showLiveComposing(state.text)
            is DictationState.Finishing -> showLiveComposing(state.text)
            is DictationState.Done -> {
                ticket.redeem { commitVoice(state.text, it) }
                ticket.editor.launch {
                    delay(500)
                    // You may have started on the next one.
                    if (dictation !== ticket) return@launch
                    speech.reset()
                    voiceMode = false
                }
            }
            is DictationState.Error -> {
                clearLiveComposing()
                yap.haptics.errorPulse()
                // Why nothing was sent to the cloud stays up until you've read it: see LocalOnlyPanel.
                if (state.local == null) ticket.editor.launch {
                    delay(1_400)
                    if (dictation === ticket) speech.reset()
                }
            }
            DictationState.Idle -> Unit
        }
    }

    private fun showLiveComposing(text: String) {
        val ic = currentInputConnection ?: return
        if (text.isBlank()) return
        if (!composingLive) {
            composingLive = true
            ic.beginBatchEdit()
            val before = ic.getTextBeforeCursor(1, 0)?.toString().orEmpty()
            if (before.isNotEmpty() && !before.last().isWhitespace()) ic.commitText(" ", 1)
            ic.endBatchEdit()
        }
        lastLiveText = text
        ic.setComposingText(text, 1)
    }

    private fun clearLiveComposing() {
        if (!composingLive) return
        currentInputConnection?.setComposingText("", 1)
        currentInputConnection?.finishComposingText()
        composingLive = false
        lastLiveText = ""
    }

    private fun commitVoice(raw: String, editor: EditorSession) {
        val ic = currentInputConnection
        val item = yap.commitDictation(raw, YapDictationSource.KEYBOARD, copyToClipboard = false, keep = editor.mayKeep)
        val text = item?.formattedText ?: raw
        learnText(text)
        offerPolish(item?.id, text, editor)
        if (ic != null) {
            if (composingLive) {
                ic.setComposingText(text, 1)
                ic.finishComposingText()
            } else {
                insertText(text)
            }
            ic.commitText(" ", 1)
        }
        composingLive = false
        lastLiveText = ""
        updateAutoShift()
    }

    /** Ask Gemini Nano to proofread what we just inserted; offer the result as a ✨ chip. */
    private fun offerPolish(dictationId: String?, text: String, editor: EditorSession) {
        if (dictationId == null || !yap.repository.settings.value.aiPolishDictations) return
        if (!com.yapdictate.android.ai.YapNano.isReady || !editor.maySuggest) return
        editor.launch { editor ->
            val better = editor.still { com.yapdictate.android.ai.YapNano.polish(this@YapInputMethodService, text) } ?: return@launch
            if (!textBefore(text.length + 1).endsWith(text + " ")) return@launch // user moved on
            pendingPolish = PendingPolish(dictationId, text, better)
            strip = SuggestionStrip(StripKind.Polish, listOf(Suggestion(better, emphasized = true)))
            yap.haptics.keyTick()
        }
    }

    // ---- helpers ----

    private fun updateAutoShift() {
        if (shift == ShiftState.Locked || emojiQuery != null) return
        val info = currentInputEditorInfo ?: return
        val ic = currentInputConnection ?: return
        val caps = info.inputType != InputType.TYPE_NULL && ic.getCursorCapsMode(info.inputType) != 0 ||
            noteInput != null && startsListItem(ic)
        shift = if (caps) ShiftState.Once else ShiftState.Off
    }

    /** Right after "• " or a box, where a sentence starts as much as on any other line. */
    private fun startsListItem(ic: InputConnection): Boolean {
        val line = ic.getTextBeforeCursor(6, 0)?.toString().orEmpty().substringAfterLast('\n')
        return NoteText.prefix(line, 0)?.length == line.length
    }
}
