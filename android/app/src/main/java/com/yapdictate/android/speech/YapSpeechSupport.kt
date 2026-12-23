package com.yapdictate.android.speech

import android.content.Context
import android.content.Intent
import android.os.Build
import android.speech.ModelDownloadListener
import android.speech.RecognitionSupport
import android.speech.RecognitionSupportCallback
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.Locale

sealed interface OfflineSpeech {
    data object Unknown : OfflineSpeech
    data class Installed(val language: String) : OfflineSpeech
    data class Downloading(val language: String, val percent: Int?) : OfflineSpeech
    data class Downloadable(val language: String) : OfflineSpeech
    data class Unsupported(val reason: String) : OfflineSpeech
}

/**
 * Makes sure the on-device speech model for the user's language is actually installed, so
 * dictation keeps working with no network. Must be called on the main thread.
 */
object YapSpeechSupport {
    private const val TAG = "YapSpeechSupport"

    private val _state = MutableStateFlow<OfflineSpeech>(OfflineSpeech.Unknown)
    val state: StateFlow<OfflineSpeech> = _state.asStateFlow()

    private fun intentFor(tag: String) = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
        putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
        putExtra(RecognizerIntent.EXTRA_LANGUAGE, tag)
    }

    private fun matches(available: List<String>, want: Locale): String? {
        val exact = available.firstOrNull { Locale.forLanguageTag(it).let { l -> l.language == want.language && l.country == want.country } }
        return exact ?: available.firstOrNull { Locale.forLanguageTag(it).language == want.language }
    }

    private var lastCheckAt = 0L
    private var checking = false

    /**
     * Each check binds a throwaway recognizer, and on this platform that leaks a system session
     * slot — so Yap only checks when you ask, and remembers the answer.
     */
    fun restore(context: Context) {
        val saved = context.getSharedPreferences("yap_speech", Context.MODE_PRIVATE).getString("offline", null) ?: return
        val (kind, value) = saved.split('|', limit = 2).let { it[0] to it.getOrElse(1) { "" } }
        _state.value = when (kind) {
            "installed" -> OfflineSpeech.Installed(value)
            "downloadable" -> OfflineSpeech.Downloadable(value)
            "unsupported" -> OfflineSpeech.Unsupported(value)
            else -> OfflineSpeech.Unknown
        }
    }

    private fun persist(context: Context) {
        val v = when (val s = _state.value) {
            is OfflineSpeech.Installed -> "installed|${s.language}"
            is OfflineSpeech.Downloadable -> "downloadable|${s.language}"
            is OfflineSpeech.Unsupported -> "unsupported|${s.reason}"
            else -> return
        }
        context.getSharedPreferences("yap_speech", Context.MODE_PRIVATE).edit().putString("offline", v).apply()
    }

    /** Check the language pack; if [autoDownload], start fetching it when it's missing. */
    fun check(context: Context, autoDownload: Boolean = false) {
        // Each check binds a recognizer; never stack them, and don't re-check constantly.
        val now = System.currentTimeMillis()
        if (checking || (now - lastCheckAt < 60_000 && _state.value !is OfflineSpeech.Downloading && _state.value != OfflineSpeech.Unknown)) return
        // Never compete with an active dictation for a recognizer slot.
        if (!YapMic.isFree) return
        lastCheckAt = now
        if (Build.VERSION.SDK_INT < 33) {
            _state.value = OfflineSpeech.Unsupported("Needs Android 13+")
            return
        }
        val app = context.applicationContext
        if (!SpeechRecognizer.isOnDeviceRecognitionAvailable(app)) {
            _state.value = OfflineSpeech.Unsupported("No on-device recognizer")
            return
        }
        val locale = Locale.getDefault()
        val tag = locale.toLanguageTag()
        val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(app)
        checking = true
        var cleaned = false
        val cleanup = {
            if (!cleaned) {
                cleaned = true
                checking = false
                runCatching { recognizer.destroy() }
            }
        }
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ cleanup() }, 5_000)
        recognizer.checkRecognitionSupport(intentFor(tag), app.mainExecutor, object : RecognitionSupportCallback {
            override fun onSupportResult(support: RecognitionSupport) {
                cleanup()
                val installed = matches(support.installedOnDeviceLanguages, locale)
                val pending = matches(support.pendingOnDeviceLanguages, locale)
                val supported = matches(support.supportedOnDeviceLanguages, locale)
                Log.d(TAG, "installed=${support.installedOnDeviceLanguages} pending=${support.pendingOnDeviceLanguages} supported=${support.supportedOnDeviceLanguages.size}")
                _state.value = when {
                    installed != null -> OfflineSpeech.Installed(installed)
                    pending != null -> OfflineSpeech.Downloading(pending, null)
                    supported != null -> OfflineSpeech.Downloadable(supported)
                    else -> OfflineSpeech.Unsupported("$tag isn't available offline")
                }
                persist(app)
                if (autoDownload && _state.value is OfflineSpeech.Downloadable) download(app)
            }

            override fun onError(error: Int) {
                cleanup()
                Log.w(TAG, "support check error $error")
                _state.value = OfflineSpeech.Unsupported("Couldn't check ($error)")
            }
        })
    }

    fun download(context: Context) {
        if (Build.VERSION.SDK_INT < 33) return
        val app = context.applicationContext
        val lang = (_state.value as? OfflineSpeech.Downloadable)?.language ?: Locale.getDefault().toLanguageTag()
        val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(app)
        _state.value = OfflineSpeech.Downloading(lang, null)
        if (Build.VERSION.SDK_INT >= 34) {
            recognizer.triggerModelDownload(intentFor(lang), app.mainExecutor, object : ModelDownloadListener {
                override fun onProgress(completedPercent: Int) {
                    _state.value = OfflineSpeech.Downloading(lang, completedPercent)
                }

                override fun onSuccess() {
                    recognizer.destroy()
                    _state.value = OfflineSpeech.Installed(lang)
                    persist(app)
                }

                override fun onScheduled() {
                    // Android will fetch it when conditions allow (e.g. Wi-Fi); re-check later.
                    recognizer.destroy()
                    _state.value = OfflineSpeech.Downloading(lang, null)
                }

                override fun onError(error: Int) {
                    recognizer.destroy()
                    Log.w(TAG, "model download error $error")
                    check(app)
                }
            })
        } else {
            recognizer.triggerModelDownload(intentFor(lang))
            recognizer.destroy()
        }
    }
}
