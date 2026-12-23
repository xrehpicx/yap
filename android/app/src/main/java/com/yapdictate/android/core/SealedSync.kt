package com.yapdictate.android.core

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Sealed sync with the Mac (E2EE v2): the envelope and its keys. A port of `YapPhoneSyncE2EE.swift`,
 * held to the same vectors by `SealedSyncTest`. The wire format is Yap for Mac's; it can't change
 * here alone.
 *
 *   root        SHA-256(token): all a Mac keeps of the token, so both sides have it
 *   keys        HKDF-SHA256(root, salt: domain, info: domain/purpose ‖ epoch)
 *   record key  HKDF-SHA256(direction key, salt: the message's 16 random bytes, info: domain/record)
 *   body        ChaCha20-Poly1305(record key, nonce: 0⁴ ‖ sequence, AAD: context)
 *   header tag  HMAC-SHA256(direction's header key, context)
 *   context     domain ‖ header fields ‖ method ‖ target ‖ salt of the request being answered
 *
 * The method, the path and the sizes stay readable on the network. Nothing else does, and the
 * token is never sent.
 */
internal object SealedSync {
    const val VERSION = 2
    private const val EPOCH = 1
    private const val DOMAIN = "yap.phone-sync.e2ee.v2"
    /** On every answer from a Mac that can do this. A hint: only a sealed answer proves anything. */
    const val ADVERTISEMENT = "x-yap-e2ee"
    private const val SCHEME = "Yap-E2EE"
    /** Asked, sealed and empty, before anything else: the answer proves the Mac holds the key. */
    const val HELLO_PATH = "/v1/e2ee"

    private const val MAX_BYTES = 40 * 1024 * 1024
    private const val SALT_BYTES = 16
    private const val TAG_BYTES = 16
    private const val HMAC_BYTES = 32

    /** The message isn't what the holder of the key sealed for this route, or isn't one at all. */
    class NotAuthentic(why: String) : Exception(why)

    enum class Direction(val code: Byte, val wire: String) { ToMac(1, "to-mac"), ToPhone(2, "to-phone") }

    /** [Resync]: the Mac did not look at the request, as it was sealed for another run of Yap or another time. */
    enum class Kind(val code: Byte) { Message(0), Resync(1) }

    fun isAdvertised(headers: Map<String, String>): Boolean =
        headers[ADVERTISEMENT]?.takeIf { it.length <= 64 }?.split(',')?.any { it.trim() == "$VERSION" } == true

    // ---------- keys ----------

    /** What both sides work out from the pairing's token. Never prints any of it. */
    class Keys(token: String) {
        private val root = MessageDigest.getInstance("SHA-256").digest(token.toByteArray())
        /** Names the pairing on the wire. Says nothing about the token. */
        val id: ByteArray = derive("key-id", 16)
        val name: String get() = id.joinToString("") { "%02x".format(it) }

        internal fun header(direction: Direction) = derive("header/${direction.wire}", 32)

        internal fun record(direction: Direction, salt: ByteArray) =
            hkdf(derive("body/${direction.wire}", 32), salt, "$DOMAIN/record".toByteArray(), 32)

        private fun derive(purpose: String, bytes: Int) =
            hkdf(root, DOMAIN.toByteArray(), "$DOMAIN/$purpose".toByteArray() + int(EPOCH), bytes)

        override fun toString() = "Keys(redacted)"
    }

    private fun hmac(key: ByteArray, data: ByteArray): ByteArray =
        Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); doFinal(data) }

    /** RFC 5869, for up to one block of output: nothing here needs more. */
    private fun hkdf(key: ByteArray, salt: ByteArray, info: ByteArray, bytes: Int): ByteArray =
        hmac(hmac(salt, key), info + 1).copyOf(bytes)

    fun randomBytes(count: Int) = ByteArray(count).also(SecureRandom()::nextBytes)

    // ---------- header ----------

    /**
     * 104 bytes, big-endian: version, direction, kind, 0, epoch (4), key id (16), salt (16),
     * instance (16), sequence (8), milliseconds since 1970 (8), then the HMAC tag (32).
     */
    class Header(
        val direction: Direction,
        val kind: Kind = Kind.Message,
        val keyId: ByteArray,
        /** The run of Yap on the Mac this is for, or from. Zeros when not known yet. */
        val instance: ByteArray,
        val sequence: Long,
        val timestamp: Long,
        /** Random for every message: its key comes from it, and the Mac takes it once. */
        val salt: ByteArray = randomBytes(SALT_BYTES),
    ) {
        internal val fields: ByteArray
            get() = ByteBuffer.allocate(FIELD_BYTES)
                .put(VERSION.toByte()).put(direction.code).put(kind.code).put(0)
                .putInt(EPOCH).put(keyId).put(salt).put(instance).putLong(sequence).putLong(timestamp).array()

        companion object {
            const val FIELD_BYTES = 72
            const val BYTES = FIELD_BYTES + HMAC_BYTES
            val UNKNOWN_INSTANCE = ByteArray(16)

            /** Reads the fields without believing them. */
            internal fun parse(raw: ByteArray): Header {
                if (raw.size != BYTES || raw[0] != VERSION.toByte() || raw[3] != 0.toByte()) throw NotAuthentic("malformed header")
                val from = ByteBuffer.wrap(raw, 4, BYTES - 4)
                if (from.int != EPOCH) throw NotAuthentic("wrong epoch")
                fun take() = ByteArray(16).also { from.get(it) }
                val keyId = take()
                val salt = take()
                val instance = take()
                return Header(
                    Direction.entries.find { it.code == raw[1] } ?: throw NotAuthentic("malformed header"),
                    Kind.entries.find { it.code == raw[2] } ?: throw NotAuthentic("malformed header"),
                    keyId, instance, from.long, from.long, salt,
                )
            }
        }
    }

    // ---------- contents ----------

    /**
     * What's inside: the status of an answer (0 in a request), the headers and the body.
     *
     *   status (2) ‖ header count (2) ‖ { name length (2) ‖ name ‖ value length (2) ‖ value } ‖ body
     *
     * Names are lowercase and in order, so the same contents are always the same bytes.
     */
    class Frame(val status: Int = 0, val headers: Map<String, String> = emptyMap(), val body: ByteArray = ByteArray(0)) {
        internal fun encoded(): ByteArray {
            require(status in 0..999 && headers.size <= MAX_HEADERS && body.size <= MAX_BYTES) { "too much to seal" }
            val out = ByteArrayOutputStream(body.size + 512)
            out.write(short(status))
            out.write(short(headers.size))
            for ((name, value) in headers.toSortedMap()) {
                val n = name.toByteArray()
                val v = value.toByteArray()
                require(isName(n) && isValue(v)) { "not a header" }
                out.write(short(n.size)); out.write(n)
                out.write(short(v.size)); out.write(v)
            }
            out.write(body)
            return out.toByteArray()
        }

        override fun toString() = "Frame(status: $status, ${body.size} bytes)"

        companion object {
            private const val MAX_HEADERS = 32

            internal fun decode(data: ByteArray): Frame {
                val from = ByteBuffer.wrap(data)
                fun number(): Int = if (from.remaining() >= 2) from.short.toInt() and 0xFFFF else throw NotAuthentic("malformed contents")
                fun take(count: Int): ByteArray =
                    if (from.remaining() >= count) ByteArray(count).also { from.get(it) } else throw NotAuthentic("malformed contents")

                val status = number()
                val count = number()
                if (status > 999 || count > MAX_HEADERS) throw NotAuthentic("malformed contents")
                val headers = HashMap<String, String>()
                repeat(count) {
                    val name = take(number())
                    val value = take(number())
                    if (!isName(name) || !isValue(value) || headers.put(String(name), String(value)) != null) throw NotAuthentic("malformed contents")
                }
                return Frame(status, headers, take(from.remaining()))
            }

            private fun isName(bytes: ByteArray) = bytes.size in 1..64 &&
                bytes.all { it in 'a'.code..'z'.code || it in '0'.code..'9'.code || it == '-'.code.toByte() }

            /** No line break, nor any other control character, can get into a header this way. */
            private fun isValue(bytes: ByteArray) = bytes.size <= 4096 && bytes.all { it !in 0..0x1F && it != 0x7F.toByte() }
        }
    }

    // ---------- sealing and opening ----------

    /**
     * What a message is about. An answer is also tied to the one request it answers, by that
     * request's salt, so an answer to any other request doesn't open.
     */
    class Context(private val method: String, private val target: String, private val requestSalt: ByteArray = ByteArray(0)) {
        fun answering(request: Header) = Context(method, target, request.salt)

        internal fun bytes(header: Header): ByteArray {
            val out = ByteArrayOutputStream()
            out.write(DOMAIN.toByteArray())
            out.write(header.fields)
            for (part in listOf(method.toByteArray(), target.toByteArray(), requestSalt)) {
                out.write(int(part.size))
                out.write(part)
            }
            return out.toByteArray()
        }
    }

    /** [header] goes in `Authorization` with a request, and in front of [body] in an answer. */
    class Envelope(val header: ByteArray, val body: ByteArray) {
        val authorization: String get() = "$SCHEME ${Base64.getEncoder().encodeToString(header)}"

        companion object {
            /** Splits an answer's bytes. */
            fun fromAnswer(data: ByteArray): Envelope {
                if (data.size !in Header.BYTES + TAG_BYTES..MAX_BYTES) throw NotAuthentic("not a sealed answer")
                return Envelope(data.copyOf(Header.BYTES), data.copyOfRange(Header.BYTES, data.size))
            }

            fun fromAuthorization(value: String?, body: ByteArray): Envelope? {
                val encoded = value?.takeIf { it.startsWith("$SCHEME ", ignoreCase = true) }?.substringAfter(' ') ?: return null
                return Envelope(runCatching { Base64.getDecoder().decode(encoded) }.getOrDefault(ByteArray(0)), body)
            }
        }
    }

    fun seal(frame: Frame, header: Header, context: Context, keys: Keys): Envelope {
        val bytes = context.bytes(header)
        val cipher = cipher(Cipher.ENCRYPT_MODE, header, keys, bytes)
        return Envelope(header.fields + hmac(keys.header(header.direction), bytes), cipher.doFinal(frame.encoded()))
    }

    /** Throws [NotAuthentic] unless the holder of [keys] sealed exactly this, for exactly this. */
    fun open(envelope: Envelope, direction: Direction, context: Context, keys: Keys): Pair<Header, Frame> {
        if (envelope.body.size !in TAG_BYTES..MAX_BYTES) throw NotAuthentic("not a sealed message")
        val header = Header.parse(envelope.header)
        if (header.direction != direction) throw NotAuthentic("wrong direction")
        if (!MessageDigest.isEqual(header.keyId, keys.id)) throw NotAuthentic("unknown key")
        val bytes = context.bytes(header)
        val tag = envelope.header.copyOfRange(Header.FIELD_BYTES, Header.BYTES)
        if (!MessageDigest.isEqual(tag, hmac(keys.header(direction), bytes))) throw NotAuthentic("not for this route")
        val plain = try {
            cipher(Cipher.DECRYPT_MODE, header, keys, bytes).doFinal(envelope.body)
        } catch (e: GeneralSecurityException) {
            throw NotAuthentic("doesn't open")
        }
        return header to Frame.decode(plain)
    }

    private fun cipher(mode: Int, header: Header, keys: Keys, aad: ByteArray): Cipher =
        Cipher.getInstance("ChaCha20-Poly1305").apply {
            val nonce = ByteBuffer.allocate(12).putInt(0).putLong(header.sequence).array()
            init(mode, SecretKeySpec(keys.record(header.direction, header.salt), "ChaCha20"), IvParameterSpec(nonce))
            updateAAD(aad)
        }

    private fun int(n: Int): ByteArray = ByteBuffer.allocate(4).putInt(n).array()
    private fun short(n: Int): ByteArray = ByteBuffer.allocate(2).putShort(n.toShort()).array()
}
