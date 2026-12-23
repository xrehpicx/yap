package com.yapdictate.android.core

import com.yapdictate.android.core.SealedSync.Context
import com.yapdictate.android.core.SealedSync.Direction
import com.yapdictate.android.core.SealedSync.Envelope
import com.yapdictate.android.core.SealedSync.Frame
import com.yapdictate.android.core.SealedSync.Header
import com.yapdictate.android.core.SealedSync.Keys
import com.yapdictate.android.core.SealedSync.Kind
import java.util.concurrent.atomic.AtomicLong

internal class MacRequest(
    val method: String,
    val path: String,
    val body: ByteArray = ByteArray(0),
    /** Names are lowercase. */
    val headers: Map<String, String> = emptyMap(),
    val connectTimeoutMs: Int = 4_500,
    val readTimeoutMs: Int = 8_000,
)

/** Header names are lowercase. */
internal class MacAnswer(val status: Int, val headers: Map<String, String> = emptyMap(), val body: ByteArray = ByteArray(0))

internal fun interface MacHttp {
    fun send(request: MacRequest, host: String, port: Int): MacAnswer
}

/** What went wrong, in words for the person holding the phone. */
internal class MacSyncException(message: String) : Exception(message)

/** Remembers which pairings have been sealed, for as long as the pairing itself is remembered. */
internal interface SealPins {
    fun has(keyName: String): Boolean
    /** Returns once it is kept for good, and throws if it can't be. */
    fun keep(keyName: String)
}

/**
 * Seals what a paired phone sends its Mac, once the Mac can open it. The same rules as
 * `YapPhoneSyncE2EETransport` on iPhone:
 *
 * - A Mac that never said it can do this gets what it always got.
 * - One that says so is asked with a sealed hello. The first answer sealed with the pairing's own
 *   key pins the pairing: from then on nothing goes to that Mac in the clear and nothing it says
 *   in the clear is believed, whatever anyone on the network claims. Pairing again starts over.
 *
 * One thing is stricter here. The iPhone finds out from the answer to its first request, which
 * has the token in it. This asks `/v1/ping` first, which has nothing in it worth reading.
 *
 * Blocking; call it off the main thread.
 */
internal class SealedTransport(
    private val http: MacHttp,
    private val pins: SealPins,
    private val now: () -> Long = System::currentTimeMillis,
) {
    /** The run of Yap on the Mac, and how far its clock is ahead of this one. */
    private class Session(val instance: ByteArray, val offset: Long)

    private val lock = Any()
    private val sessions = HashMap<String, Session>()
    /** Whether the Mac at an address said it can do this, the last time it said anything. */
    private val advertised = HashMap<String, Boolean>()
    /** Sealed at least once since the app started, even if that couldn't be written down. */
    private val sealed = HashSet<String>()
    private val sequence = AtomicLong()

    /** Sends something with nothing secret in it: finding a Mac, and pairing with one. */
    fun sendOpen(request: MacRequest, host: String, port: Int): MacAnswer =
        http.send(request, host, port).also { note(SealedSync.isAdvertised(it.headers), host, port) }

    fun send(request: MacRequest, token: String, host: String, port: Int): MacAnswer {
        val keys = Keys(token)
        if (mustSeal(keys)) return sendSealed(request, keys, host, port)
        val canSeal = synchronized(lock) { advertised["$host:$port"] }
            ?: SealedSync.isAdvertised(sendOpen(MacRequest("GET", PING_PATH), host, port).headers)
        if (canSeal && hello(keys, host, port)) return sendSealed(request, keys, host, port)

        // Looked at again here: another request may have sealed the pairing in the meantime.
        if (mustSeal(keys)) return sendSealed(request, keys, host, port)
        val answer = sendOpen(request.with(request.body, request.headers + ("authorization" to "Bearer $token")), host, port)
        // Refused by a Mac that can seal: it may hold this pairing to it already. It did nothing
        // with the request, so it can be sent again.
        if (answer.status == 401 && SealedSync.isAdvertised(answer.headers) && hello(keys, host, port)) {
            return sendSealed(request, keys, host, port)
        }
        return answer
    }

    /** Whether everything for this pairing is sealed from now on. */
    fun mustSeal(token: String): Boolean = mustSeal(Keys(token))

    private fun mustSeal(keys: Keys) = synchronized(lock) { keys.name in sealed } || pins.has(keys.name)

    private fun sendSealed(request: MacRequest, keys: Keys, host: String, port: Int): MacAnswer {
        // Twice, since a Mac that was started again, or whose clock is far off, says so instead
        // of doing what was asked.
        repeat(2) {
            if (!pins.has(keys.name)) pins.keep(keys.name)
            if (session(keys) == null && !hello(keys, host, port)) throw MacSyncException(NO_LONGER_SEALED)
            val (header, frame) = exchange(request, keys, host, port)
            if (header.kind == Kind.Resync) adopt(header, keys)
            else return MacAnswer(frame.status, frame.headers, frame.body)
        }
        throw MacSyncException(NOT_BELIEVED)
    }

    /** True once the Mac has proved it holds the key; false for one from before this. */
    private fun hello(keys: Keys, host: String, port: Int): Boolean {
        val header = try {
            exchange(MacRequest("POST", SealedSync.HELLO_PATH), keys, host, port).first
        } catch (e: NotKnownHere) {
            note(false, host, port)
            return false
        }
        synchronized(lock) { sealed += keys.name }
        pins.keep(keys.name)
        adopt(header, keys)
        return true
    }

    private class NotKnownHere : Exception()

    private fun exchange(request: MacRequest, keys: Keys, host: String, port: Int): Pair<Header, Frame> {
        val session = session(keys)
        val header = Header(
            Direction.ToMac, keyId = keys.id, instance = session?.instance ?: Header.UNKNOWN_INSTANCE,
            sequence = sequence.incrementAndGet(), timestamp = (now() + (session?.offset ?: 0)).coerceAtLeast(0),
        )
        val context = Context(request.method, request.path)
        val contents = Frame(headers = request.headers + ("content-type" to "application/json"), body = request.body)
        val envelope = SealedSync.seal(contents, header, context, keys)
        val answer = http.send(request.with(envelope.body, mapOf("authorization" to envelope.authorization)), host, port)
        if (answer.status == 200) {
            try {
                return SealedSync.open(Envelope.fromAnswer(answer.body), Direction.ToPhone, context.answering(header), keys)
            } catch (e: SealedSync.NotAuthentic) {
                throw MacSyncException(NOT_BELIEVED)
            }
        }
        // Said in the clear, so all that's believed is that the request was turned away.
        throw when (answer.status) {
            404, 405 -> if (request.path == SealedSync.HELLO_PATH) NotKnownHere() else MacSyncException(NOT_BELIEVED)
            // A Mac from before this says 401 to a header it can't read. One that can read it means
            // it doesn't know this phone, which it can't prove, and neither can anyone pretending.
            401 -> when {
                SealedSync.isAdvertised(answer.headers) -> MacSyncException(NOT_RECOGNIZED)
                mustSeal(keys) -> MacSyncException(NO_LONGER_SEALED)
                else -> NotKnownHere()
            }
            408, 429, 503 -> MacSyncException("Your Mac is busy. Try again in a moment.")
            413 -> MacSyncException("That's more than your Mac takes at once.")
            else -> MacSyncException(NOT_BELIEVED)
        }
    }

    private fun MacRequest.with(body: ByteArray, headers: Map<String, String>) =
        MacRequest(method, path, body, headers, connectTimeoutMs, readTimeoutMs)

    private fun session(keys: Keys) = synchronized(lock) { sessions[keys.name] }

    /** Takes the Mac's own word, sealed, for which run of Yap it is and what time it has. */
    private fun adopt(header: Header, keys: Keys) {
        synchronized(lock) { sessions[keys.name] = Session(header.instance, header.timestamp - now()) }
    }

    private fun note(canSeal: Boolean, host: String, port: Int) {
        synchronized(lock) { advertised["$host:$port"] = canSeal }
    }

    companion object {
        const val PING_PATH = "/v1/ping"
        /** A Mac that could do this, or something pretending to be it, now says it can't. */
        const val NO_LONGER_SEALED = "Your Mac stopped encrypting sync, so nothing was sent. Update Yap on your Mac."
        const val NOT_RECOGNIZED = "Your Mac doesn't recognize this phone. If you removed it there, unpair and pair again."
        const val NOT_BELIEVED = "Something answered that couldn't prove it's your Mac, so Yap ignored it. Try again on a network you trust."
    }
}
