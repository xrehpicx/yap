package com.yapdictate.android.service

import android.content.Context
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.Locale

class YapTtsSpeaker(context: Context) {
    private val _isSpeaking = MutableStateFlow(false)
    val isSpeaking: StateFlow<Boolean> = _isSpeaking.asStateFlow()

    private var ready = false
    private var pendingText: String? = null

    private val engine = TextToSpeech(context.applicationContext) { status ->
        if (status == TextToSpeech.SUCCESS) {
            ready = true
            pendingText?.let {
                pendingText = null
                speakInternal(it)
            }
        }
    }.apply {
        setOnUtteranceProgressListener(object : UtteranceProgressListener() {
            override fun onStart(utteranceId: String?) {
                _isSpeaking.value = true
            }

            override fun onDone(utteranceId: String?) {
                _isSpeaking.value = false
            }

            @Deprecated("Deprecated in Java")
            override fun onError(utteranceId: String?) {
                _isSpeaking.value = false
            }
        })
    }

    fun toggleSpeak(text: String) {
        if (_isSpeaking.value) {
            stop()
            return
        }
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return
        if (!ready) {
            pendingText = trimmed
            return
        }
        speakInternal(trimmed)
    }

    fun stop() {
        engine.stop()
        _isSpeaking.value = false
    }

    private fun speakInternal(text: String) {
        engine.language = Locale.getDefault()
        engine.setSpeechRate(1.04f)
        engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, "yap-recap")
    }
}
