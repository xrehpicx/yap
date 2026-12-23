package com.yapdictate.android.core

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.Proxy
import java.net.SocketTimeoutException
import java.net.URL
import java.net.UnknownHostException

/** Where an address is, as far as sending something to the Mac over plain HTTP goes. */
internal enum class SyncPlace {
    /** This phone, or a private, unique-local or link-local range: no router passes these on to the internet. */
    Lan,
    /** 100.64.0.0/10. Tailscale's, but only while its VPN is on; otherwise it's the mobile carrier's. */
    Tailnet,
    /** Anywhere else, even when it happens to be on the network the phone is on. */
    Public,
}

internal fun placeOf(address: InetAddress): SyncPlace {
    val b = address.address.map { it.toInt() and 0xff }
    return when {
        address.isLoopbackAddress -> SyncPlace.Lan
        b.size == 4 -> when {
            b[0] == 10 || b[0] == 172 && b[1] in 16..31 || b[0] == 192 && b[1] == 168 || b[0] == 169 && b[1] == 254 -> SyncPlace.Lan
            b[0] == 100 && b[1] in 64..127 -> SyncPlace.Tailnet
            else -> SyncPlace.Public
        }
        // fc00::/7 and fe80::/10
        b[0] and 0xfe == 0xfc || b[0] == 0xfe && b[1] and 0xc0 == 0x80 -> SyncPlace.Lan
        else -> SyncPlace.Public
    }
}

/**
 * The only way Yap opens an http:// connection.
 *
 * Yap and the Mac speak plain HTTP to each other, sealed inside once they're paired, and Android's
 * network_security_config.xml can't say "only on my own network". So it's decided here, and in a
 * way that nothing can come between the decision and the connection: the name is looked up once,
 * the address that comes out is checked, and that very address is what's connected to. A name that
 * answers differently the second time (DNS rebinding) is never asked a second time, a proxy set on
 * the phone is passed by, and redirects aren't followed.
 */
internal class LanHttp(
    private val resolve: (String) -> List<InetAddress> = { InetAddress.getAllByName(it).toList() },
    /** What Yap's traffic goes over right now, if that's known. Without it, Tailscale's addresses are refused. */
    private val network: () -> PhoneNetwork? = { null },
    /** Whether this phone lets Yap reach an address on the Wi-Fi network. */
    private val mayReach: (InetAddress) -> Boolean = { true },
    private val open: (URL) -> HttpURLConnection = { it.openConnection(Proxy.NO_PROXY) as HttpURLConnection },
) : MacHttp {

    /** The one address to use for [host]. Throws unless it's on a network of yours. */
    fun locate(host: String): InetAddress {
        val name = host.trim().removeSurrounding("[", "]")
        val found = try {
            resolve(name)
        } catch (e: UnknownHostException) {
            throw IllegalStateException("Couldn't find \"$name\" — check the address, and that both devices are on the same Wi-Fi or Tailscale.", e)
        }
        // A Mac's .local name often has a public IPv6 address next to its private one. That one is passed over.
        val places = found.map { it to placeOf(it) }
        val lan = places.filter { it.second == SyncPlace.Lan }.map { it.first }
        val tailnet = places.filter { it.second == SyncPlace.Tailnet }.map { it.first }
        val usable = lan + if (tailnet.isNotEmpty() && network()?.isTailnet == true) tailnet else emptyList()
        return usable.minByOrNull { if (it is Inet4Address) 0 else if (it.isLinkLocalAddress) 2 else 1 }
            ?: error(
                if (tailnet.isNotEmpty()) "\"$name\" is a Tailscale address. Turn Tailscale on on this phone, then try again."
                else "\"$name\" isn't on your own network. Yap only connects to your Mac over a private network or Tailscale."
            )
    }

    /** One request, one answer, whatever its status. */
    override fun send(request: MacRequest, host: String, port: Int): MacAnswer {
        val address = locate(host)
        check(mayReach(address)) { LOCAL_NETWORK_BLOCKED }
        val conn = open(URL("http", literal(address), port, request.path)).apply {
            requestMethod = request.method
            // The Mac never redirects, and nothing else gets to send a token somewhere new.
            instanceFollowRedirects = false
            useCaches = false
            connectTimeout = request.connectTimeoutMs
            readTimeout = request.readTimeoutMs
            setRequestProperty("Host", "${host.trim().let { if (':' in it && !it.startsWith("[")) "[$it]" else it }}:$port")
            setRequestProperty("Accept", "application/json")
            request.headers.forEach(::setRequestProperty)
            if (request.method != "GET") {
                doOutput = true
                setFixedLengthStreamingMode(request.body.size)
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
            }
        }
        try {
            if (request.method != "GET") conn.outputStream.use { it.write(request.body) }
            val status = conn.responseCode
            val body = (if (status in 200..299) conn.inputStream else conn.errorStream)?.use { it.readBytes() } ?: ByteArray(0)
            val headers = conn.headerFields.entries.filter { it.key != null }.associate { (name, values) -> name.lowercase() to values.joinToString(",") }
            return MacAnswer(status, headers, body)
        } catch (e: ConnectException) {
            throw IllegalStateException("Couldn't reach your Mac — make sure iPhone Sync is turned ON in Yap on your Mac.", e)
        } catch (e: SocketTimeoutException) {
            throw IllegalStateException("Timed out reaching your Mac — check that both devices are on the same Wi-Fi or Tailscale.", e)
        } finally {
            conn.disconnect()
        }
    }

    /** Digits only, so there's nothing left in the URL to look up. */
    private fun literal(address: InetAddress): String {
        val digits = checkNotNull(address.hostAddress)
        return if (address is Inet6Address) "[$digits]" else digits
    }
}

/** The network an app's traffic goes over. */
internal data class PhoneNetwork(val isVpn: Boolean, val addresses: List<InetAddress>) {
    /** A VPN that gave this phone an address in Tailscale's range. A carrier may hand those out too, but not as a VPN. */
    val isTailnet get() = isVpn && addresses.any { placeOf(it) == SyncPlace.Tailnet }
}

/**
 * The network Android uses for Yap at this moment. That's the VPN whenever one is on for Yap; when
 * Yap is left out of it, it's the Wi-Fi or mobile network that Yap's connections would really take.
 */
internal fun activeNetwork(context: Context): PhoneNetwork? = runCatching {
    val manager = context.getSystemService(ConnectivityManager::class.java)
    val active = manager.activeNetwork ?: return null
    PhoneNetwork(
        isVpn = manager.getNetworkCapabilities(active)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true,
        addresses = manager.getLinkProperties(active)?.linkAddresses.orEmpty().map { it.address },
    )
}.getOrNull()
