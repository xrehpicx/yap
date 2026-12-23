package com.yapdictate.android.core

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.ServerSocket
import java.net.SocketAddress
import java.net.URI
import java.net.URL
import java.util.Collections
import kotlin.concurrent.thread

class LanHttpTest {
    private fun at(address: String) = InetAddress.getByName(address)
    private val ping = MacRequest("GET", "/v1/ping", connectTimeoutMs = 2_000, readTimeoutMs = 2_000)
    private val servers = mutableListOf<ServerSocket>()

    /** A Mac on this machine that gives everyone the same answer, and remembers what it was asked. */
    private inner class Mac(val answer: String) {
        val asked: MutableList<String> = Collections.synchronizedList(mutableListOf())
        private val socket = ServerSocket(0, 10, at("127.0.0.1")).also { servers += it }
        val port get() = socket.localPort

        init {
            thread(isDaemon = true) {
                while (true) {
                    val client = try { socket.accept() } catch (e: IOException) { return@thread }
                    client.use {
                        val reader = it.getInputStream().bufferedReader()
                        asked += reader.readLine().orEmpty()
                        while (!reader.readLine().isNullOrEmpty()) Unit
                        it.getOutputStream().write(answer.toByteArray())
                        it.getOutputStream().flush()
                    }
                }
            }
        }
    }
    private fun ok(body: String) = "HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body"

    /** Notes where it was sent, and goes nowhere. */
    private class Noted(url: URL) : HttpURLConnection(url) {
        override fun connect() = Unit
        override fun disconnect() = Unit
        override fun usingProxy() = false
        override fun getResponseCode() = 200
        override fun getInputStream() = ByteArrayInputStream(ByteArray(0))
        override fun getHeaderFields() = emptyMap<String, List<String>>()
    }
    private fun noting(opened: MutableList<Noted>, tunnel: Boolean = false, resolve: (String) -> List<InetAddress>) =
        LanHttp(resolve, isTunnelUp = { tunnel }, open = { url -> Noted(url).also { opened += it } })

    private val systemProxy = ProxySelector.getDefault()
    @After fun tidy() {
        ProxySelector.setDefault(systemProxy)
        servers.forEach { it.close() }
    }

    @Test fun aNameIsLookedUpOnceAndThatAddressIsUsed() {
        val mac = Mac(ok("the Mac"))
        var lookups = 0
        // Rebinding: a private address for whoever checks, a public one for whoever connects.
        val lan = LanHttp(resolve = { if (lookups++ == 0) listOf(at("127.0.0.1")) else listOf(at("203.0.113.9")) })
        assertEquals("the Mac", String(lan.send(ping, "rebound.example", mac.port).body))
        assertEquals(1, lookups)
        assertEquals(listOf("GET /v1/ping HTTP/1.1"), mac.asked)
    }

    @Test fun theConnectionIsToTheAddressAndKeepsTheName() {
        val opened = mutableListOf<Noted>()
        noting(opened) { listOf(at("192.168.1.17")) }.send(ping, "my-mac.local", 48391)
        val conn = opened.single()
        assertEquals("http://192.168.1.17:48391/v1/ping", conn.url.toString())
        assertEquals("my-mac.local:48391", conn.getRequestProperty("Host"))
        assertFalse(conn.instanceFollowRedirects)

        noting(opened) { listOf(at("fd00::17")) }.send(ping, "fd00::17", 48391)
        assertEquals("[fd00:0:0:0:0:0:0:17]", opened.last().url.host)
        assertEquals("[fd00::17]:48391", opened.last().getRequestProperty("Host"))
    }

    @Test fun aPublicAddressIsRefusedEvenOnThePhonesOwnNetwork() {
        val opened = mutableListOf<Noted>()
        // Every address this machine really has counts as on-link; none makes a public one all right.
        for (address in listOf("18.9.22.7", "203.0.113.9", "2001:db8::1", "0.0.0.0")) {
            val e = assertThrows(IllegalStateException::class.java) { noting(opened, tunnel = true) { listOf(at(address)) }.send(ping, "mac.example", 48391) }
            assertTrue(e.message, "isn't on your own network" in e.message!!)
        }
        assertEquals(0, opened.size)
        val source = File("src/main/java").walk().filter { it.extension == "kt" }.joinToString("\n") { it.readText() }
        assertFalse("onLink" in source || "interfaceAddresses" in source)
    }

    @Test fun aPublicAddressNextToAPrivateOneIsPassedOver() {
        val opened = mutableListOf<Noted>()
        noting(opened) { listOf(at("2001:db8::1"), at("fe80::1"), at("fd00::1"), at("192.168.1.17")) }.send(ping, "my-mac.local", 48391)
        assertEquals("192.168.1.17", opened.single().url.host)
    }

    @Test fun tailscaleNeedsItsTunnel() {
        val opened = mutableListOf<Noted>()
        val e = assertThrows(IllegalStateException::class.java) { noting(opened, tunnel = false) { listOf(at("100.101.102.103")) }.send(ping, "100.101.102.103", 48391) }
        assertTrue(e.message, "Turn Tailscale on" in e.message!!)
        assertEquals(0, opened.size)
        noting(opened, tunnel = true) { listOf(at("100.101.102.103")) }.send(ping, "100.101.102.103", 48391)
        assertEquals("100.101.102.103", opened.single().url.host)
    }

    @Test fun aProxySetOnThePhoneIsPassedBy() {
        val proxy = Mac(ok("the proxy"))
        val mac = Mac(ok("the Mac"))
        val consulted = mutableListOf<URI>()
        ProxySelector.setDefault(object : ProxySelector() {
            override fun select(uri: URI): List<Proxy> { consulted += uri; return listOf(Proxy(Proxy.Type.HTTP, java.net.InetSocketAddress("127.0.0.1", proxy.port))) }
            override fun connectFailed(uri: URI?, sa: SocketAddress?, e: IOException?) = Unit
        })
        val address = "http://127.0.0.1:${mac.port}/v1/ping"
        assertEquals("the trap works", "the proxy", URI(address).toURL().openStream().reader().readText())
        consulted.clear()

        assertEquals("the Mac", String(LanHttp().send(ping, "127.0.0.1", mac.port).body))
        assertEquals(emptyList<URI>(), consulted)
        assertEquals(1, proxy.asked.size)
    }

    @Test fun aRedirectIsAnAnswerNotAnOrder() {
        val elsewhere = Mac(ok("elsewhere"))
        val mac = Mac("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:${elsewhere.port}/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        assertEquals(302, LanHttp().send(ping, "127.0.0.1", mac.port).status)
        assertEquals(emptyList<String>(), elsewhere.asked)
    }

    /** There's one door, and it's this one. */
    @Test fun nothingElseOpensAConnection() {
        val doors = File("src/main/java").walk().filter { it.extension == "kt" }
            .filter { Regex("""openConnection\(|openStream\(|HttpURLConnection""").containsMatchIn(it.readText()) }.map { it.name }.toList()
        assertEquals(listOf("LanHttp.kt"), doors)
    }
}
