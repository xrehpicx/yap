package com.yapdictate.android.core

import com.yapdictate.android.core.SealedSync.Context
import com.yapdictate.android.core.SealedSync.Direction
import com.yapdictate.android.core.SealedSync.Envelope
import com.yapdictate.android.core.SealedSync.Frame
import com.yapdictate.android.core.SealedSync.Header
import com.yapdictate.android.core.SealedSync.Keys
import com.yapdictate.android.core.SealedSync.Kind
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** Printed by scripts/phone-sync-e2ee-vectors.mjs, which the iPhone and the Mac are held to as well. */
private val vectors = SealedSyncTest::class.java.getResource("/sealed_sync_vectors.txt")!!.readText().lines()
    .filter { it.isNotBlank() }.associate { it.substringBefore(' ') to it.substringAfter(' ') }

private fun bytes(name: String): ByteArray = vectors.getValue(name).chunked(2).map { it.toInt(16).toByte() }.toByteArray()

class SealedSyncTest {
    private val keys = Keys(vectors.getValue("token"))
    private val status = "/v1/remote/status?windowMinutes=30&includeCatchUp=true"
    private fun run(from: Int) = ByteArray(16) { (from + it).toByte() }
    private val at = 1_800_000_000_000

    private val request = Header(Direction.ToMac, keyId = keys.id, instance = run(0x40), sequence = 7, timestamp = at, salt = run(0x10))
    private val sync = Context("POST", "/v1/sync")

    @Test
    fun matchesTheIphoneAndTheMacByteForByte() {
        assertArrayEquals(bytes("keyID"), keys.id)

        val body = """{"text":"Pick up oat milk — 牛奶"}""".toByteArray()
        val sealed = SealedSync.seal(Frame(headers = mapOf("content-type" to "application/json"), body = body), request, sync, keys)
        assertArrayEquals(bytes("requestHeader"), sealed.header)
        assertArrayEquals(bytes("requestBody"), sealed.body)

        val query = Header(Direction.ToMac, keyId = keys.id, instance = run(0x40), sequence = 4_294_967_297, timestamp = at + 250, salt = run(0x20))
        val asked = SealedSync.seal(Frame(), query, Context("GET", status), keys)
        assertArrayEquals(bytes("queryHeader"), asked.header)
        assertArrayEquals(bytes("queryBody"), asked.body)

        val (header, answer) = SealedSync.open(
            Envelope.fromAnswer(bytes("answerHeader") + bytes("answerBody")), Direction.ToPhone, sync.answering(request), keys
        )
        assertEquals(Kind.Message, header.kind)
        assertEquals(200, answer.status)
        assertEquals("application/json; charset=utf-8", answer.headers["content-type"])
        assertEquals("""{"ok":true}""", String(answer.body))

        val (resync, _) = SealedSync.open(
            Envelope.fromAnswer(bytes("resyncHeader") + bytes("resyncBody")), Direction.ToPhone, Context("GET", status).answering(query), keys
        )
        assertEquals(Kind.Resync, resync.kind)
        assertEquals(at + 90_000, resync.timestamp)
        assertArrayEquals(run(0x50), resync.instance)
    }

    @Test
    fun nothingChangedOpens() {
        val sealed = Envelope(bytes("requestHeader"), bytes("requestBody"))
        assertEquals(7, SealedSync.open(sealed, Direction.ToMac, sync, keys).first.sequence)
        fun refuses(envelope: Envelope, direction: Direction = Direction.ToMac, context: Context = sync, with: Keys = keys) {
            assertThrows(SealedSync.NotAuthentic::class.java) { SealedSync.open(envelope, direction, context, with) }
        }
        for (i in sealed.header.indices) refuses(Envelope(sealed.header.flipped(i), sealed.body))
        for (i in sealed.body.indices) refuses(Envelope(sealed.header, sealed.body.flipped(i)))
        refuses(sealed, context = Context("POST", "/v1/paste"))
        refuses(sealed, context = Context("PUT", "/v1/sync"))
        refuses(sealed, context = sync.answering(request))
        refuses(sealed, direction = Direction.ToPhone)
        refuses(sealed, with = Keys("another token"))
        refuses(Envelope(sealed.header.copyOf(103), sealed.body))
        refuses(Envelope(sealed.header, ByteArray(3)))
        assertThrows(SealedSync.NotAuthentic::class.java) { Envelope.fromAnswer("""{"error":"no"}""".toByteArray()) }
    }

    @Test
    fun everyMessageIsSealedDifferently() {
        fun seal() = SealedSync.seal(Frame(body = "same".toByteArray()), Header(Direction.ToMac, keyId = keys.id, instance = run(0), sequence = 1, timestamp = at), sync, keys)
        assertFalse(seal().body.contentEquals(seal().body))
    }

    @Test
    fun headersCannotSmuggleLines() {
        assertThrows(IllegalArgumentException::class.java) {
            SealedSync.seal(Frame(headers = mapOf("x-note" to "a\r\nb")), request, sync, keys)
        }
        assertThrows(IllegalArgumentException::class.java) {
            SealedSync.seal(Frame(headers = mapOf("X Note" to "a")), request, sync, keys)
        }
    }

    @Test
    fun readsTheHint() {
        fun hint(value: String) = SealedSync.isAdvertised(mapOf("x-yap-e2ee" to value))
        assertTrue(hint("2") && hint("3, 2"))
        assertFalse(hint("1") || hint("22") || hint("") || SealedSync.isAdvertised(emptyMap()))
        assertEquals("Keys(redacted)", keys.toString())
    }

    private fun ByteArray.flipped(i: Int) = copyOf().also { it[i] = (it[i].toInt() xor 1).toByte() }
}

class SealedTransportTest {
    private val token = "a token"
    private val keys = Keys(token)

    private class Pins : SealPins {
        val kept = HashSet<String>()
        var broken = false
        override fun has(keyName: String) = keyName in kept
        override fun keep(keyName: String) { if (broken) throw MacSyncException("no room"); kept += keyName }
    }

    /** Answers as Yap for Mac does (`PhoneSyncE2EEEngine.swift`), and remembers what it was sent. */
    private inner class PretendMac(var canSeal: Boolean = true, var clock: Long = 1_800_000_000_000) : MacHttp {
        var instance = SealedSync.randomBytes(16)
        var sealedOnly = false
        var forget = false
        var meddle: (MacAnswer) -> MacAnswer = { it }
        val inTheClear = ArrayList<MacRequest>()
        val asked = ArrayList<String>()
        val done = ArrayList<String>()
        private val seen = HashSet<String>()

        override fun send(request: MacRequest, host: String, port: Int): MacAnswer {
            asked += request.path
            val answer = answer(request)
            return meddle(if (canSeal) MacAnswer(answer.status, answer.headers + ("x-yap-e2ee" to "2"), answer.body) else answer)
        }

        private fun answer(request: MacRequest): MacAnswer {
            if (request.path == "/v1/ping") return MacAnswer(200, body = "{}".toByteArray())
            val authorization = request.headers["authorization"]
            val envelope = Envelope.fromAuthorization(authorization, request.body)
            if (envelope == null || !canSeal) {
                if (request.path == SealedSync.HELLO_PATH) return MacAnswer(404)
                if (authorization != "Bearer $token" || sealedOnly || forget) return MacAnswer(401)
                inTheClear += request
                done += String(request.body)
                return MacAnswer(200, body = "plain".toByteArray())
            }
            if (forget) return MacAnswer(401)
            val context = Context(request.method, request.path)
            val (header, frame) = SealedSync.open(envelope, Direction.ToMac, context, keys)
            fun seal(frame: Frame, kind: Kind = Kind.Message): MacAnswer {
                val back = Header(Direction.ToPhone, kind, keys.id, instance, 0, clock)
                val sealed = SealedSync.seal(frame, back, context.answering(header), keys)
                return MacAnswer(200, body = sealed.header + sealed.body)
            }
            if (request.path == SealedSync.HELLO_PATH) return seal(Frame(200))
            if (!header.instance.contentEquals(instance) || kotlin.math.abs(header.timestamp - clock) > 300_000) return seal(Frame(200), Kind.Resync)
            if (!seen.add(header.salt.joinToString())) return MacAnswer(400)
            sealedOnly = true
            done += String(frame.body)
            return seal(Frame(200, body = "sealed".toByteArray()))
        }
    }

    private val pins = Pins()
    private var here = 1_800_000_000_000
    private fun phone(mac: MacHttp) = SealedTransport(mac, pins) { here }
    private fun SealedTransport.sync(text: String = "hello") = String(send(MacRequest("POST", "/v1/sync", text.toByteArray()), token, "mac", 1).body)
    private fun refuses(message: String, block: () -> Unit) = assertEquals(message, assertThrows(MacSyncException::class.java, block).message)

    @Test
    fun aMacFromBeforeGetsWhatItAlwaysGot() {
        val mac = PretendMac(canSeal = false)
        val phone = phone(mac)
        assertEquals("plain", phone.sync())
        assertEquals("plain", phone.sync())
        assertEquals("asked once whether it can", listOf("/v1/ping", "/v1/sync", "/v1/sync"), mac.asked)
        assertEquals("Bearer $token", mac.inTheClear.first().headers["authorization"])
        assertTrue(pins.kept.isEmpty())
    }

    @Test
    fun theTokenNeverReachesAMacThatCanSeal() {
        val mac = PretendMac()
        assertEquals("sealed", phone(mac).sync("one"))
        assertEquals(listOf("/v1/ping", "/v1/e2ee", "/v1/sync"), mac.asked)
        assertTrue(mac.inTheClear.isEmpty())
        assertEquals(setOf(keys.name), pins.kept)
        // The app starts again: it goes straight to sealing.
        mac.asked.clear()
        assertEquals("sealed", phone(mac).sync("two"))
        assertEquals(listOf("/v1/e2ee", "/v1/sync"), mac.asked)
        assertEquals(listOf("one", "two"), mac.done)
    }

    @Test
    fun aMacUpdatedWhileTheAppRunsIsSealedFromTheNextRequest() {
        val mac = PretendMac(canSeal = false)
        val phone = phone(mac)
        phone.sync()
        mac.canSeal = true
        phone.sync() // Its answer says it can.
        assertEquals("sealed", phone.sync())
    }

    @Test
    fun onceSealedNothingIsSentInTheClearAgain() {
        val mac = PretendMac()
        val phone = phone(mac)
        phone.sync()
        mac.canSeal = false
        mac.sealedOnly = false
        refuses(SealedTransport.NO_LONGER_SEALED) { phone.sync("secret") }
        refuses(SealedTransport.NO_LONGER_SEALED) { phone(mac).sync("secret") }
        assertTrue(mac.inTheClear.isEmpty())
        assertFalse("secret" in mac.done)
    }

    @Test
    fun aRestartedMacAndAWrongClockAreCaughtUpWithOnce() {
        val mac = PretendMac()
        val phone = phone(mac)
        phone.sync("one")
        mac.instance = SealedSync.randomBytes(16)
        assertEquals("sealed", phone.sync("two"))
        mac.clock += 5 * 3_600_000
        assertEquals("sealed", phone.sync("three"))
        here -= 24 * 3_600_000
        assertEquals("sealed", phone.sync("four"))
        assertEquals("each done once", listOf("one", "two", "three", "four"), mac.done)
    }

    @Test
    fun answersThatProveNothingAreNotBelieved() {
        val mac = PretendMac()
        val phone = phone(mac)
        phone.sync()
        mac.meddle = { MacAnswer(200, it.headers, "sealed".toByteArray()) }
        refuses(SealedTransport.NOT_BELIEVED) { phone.sync() }
        // An answer to an earlier request, played back.
        var first: MacAnswer? = null
        mac.meddle = { answer -> first ?: answer.also { first = it } }
        phone.sync()
        refuses(SealedTransport.NOT_BELIEVED) { phone.sync() }
    }

    @Test
    fun aMacThatForgotThePhoneSaysSoWithoutUnpairingIt() {
        val mac = PretendMac()
        val phone = phone(mac)
        phone.sync()
        mac.forget = true
        refuses(SealedTransport.NOT_RECOGNIZED) { phone.sync() }
        assertEquals(setOf(keys.name), pins.kept)
    }

    @Test
    fun aLostPinHeals() {
        val mac = PretendMac()
        phone(mac).sync("one")
        pins.kept.clear()
        // And someone hides that the Mac can do this.
        mac.meddle = { if (mac.asked.last() == "/v1/ping") MacAnswer(it.status, emptyMap(), it.body) else it }
        assertEquals("sealed", phone(mac).sync("two"))
        assertEquals(listOf("one", "two"), mac.done)
    }

    @Test
    fun aForgedHintDoesNotLockOutAnOlderMac() {
        val mac = PretendMac(canSeal = false)
        mac.meddle = { MacAnswer(it.status, it.headers + ("x-yap-e2ee" to "2"), it.body) }
        assertEquals("plain", phone(mac).sync())
    }

    @Test
    fun aPinThatCannotBeSavedStopsTheRequest() {
        val mac = PretendMac()
        pins.broken = true
        val phone = phone(mac)
        refuses("no room") { phone.sync() }
        refuses("no room") { phone.sync() }
        assertTrue(mac.done.isEmpty() && mac.inTheClear.isEmpty())
        pins.broken = false
        assertEquals("sealed", phone.sync())
    }
}
