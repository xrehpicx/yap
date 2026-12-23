package com.yapdictate.android.core

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.net.SocketTimeoutException
import java.net.URL
import java.net.UnknownHostException
import java.util.concurrent.Executors

// Wire-compatible with Yap macOS PhoneSyncServer.swift and iOS YapPeerSync.swift!
// Endpoints:
//   GET  /v1/ping
//   POST /v1/pair
//   POST /v1/sync   (sealed with the pairing's key, or Authorization: Bearer <token>)
//   POST /v1/paste  (the same)
// SealedTransport decides which: a Mac that can encrypt never gets anything else.

const val YAP_SYNC_SERVICE_TYPE = "_yap-sync._tcp."
const val YAP_SYNC_DEFAULT_PORT = 48391

@Serializable
data class YapSyncPing(
    val app: String = "",
    val version: String = "1",
    val macName: String = "Mac",
    val pairingActive: Boolean = false,
    /** Paired phones may use its speech model, which is loaded and free. Left out by an older Mac. */
    val computeAvailable: Boolean = false
) {
    val isYap: Boolean get() = app.equals("yap", ignoreCase = true)
}

@Serializable
data class YapSyncPairRequest(
    val pin: String,
    val deviceName: String,
    val deviceId: String
)

@Serializable
data class YapSyncPairResponse(
    val token: String,
    val macName: String = "Mac",
    val host: String? = null,
    val port: Int? = null
)

@Serializable
data class YapSyncDictationWire(
    val id: String,
    val text: String,
    val rawText: String,
    val createdAt: Double,
    val source: String,
    val wordCount: Int
)

@Serializable
data class YapSyncVocabularyWire(
    val id: String,
    val spoken: String,
    val replacement: String,
    val updatedAt: Double,
    val deleted: Boolean = false
)

@Serializable
data class YapSyncSnippetWire(
    val id: String,
    val trigger: String,
    val expansion: String,
    val updatedAt: Double,
    val deleted: Boolean = false
)

@Serializable
data class YapSyncAmbientTurnWire(
    val id: String,
    val speaker: String,
    val text: String,
    val timestamp: Double,
    val source: String
)

@Serializable
data class YapSyncPayload(
    val deviceId: String,
    val deviceName: String,
    val since: Double,
    val dictations: List<YapSyncDictationWire> = emptyList(),
    val vocabulary: List<YapSyncVocabularyWire> = emptyList(),
    val snippets: List<YapSyncSnippetWire> = emptyList(),
    val ambientTurns: List<YapSyncAmbientTurnWire> = emptyList()
)

@Serializable
data class YapSyncResponse(
    val deviceId: String = "",
    val deviceName: String = "",
    val since: Double = 0.0,
    val dictations: List<YapSyncDictationWire> = emptyList(),
    val vocabulary: List<YapSyncVocabularyWire> = emptyList(),
    val snippets: List<YapSyncSnippetWire> = emptyList(),
    val ambientTurns: List<YapSyncAmbientTurnWire> = emptyList(),
    val serverTime: Double = 0.0,
    val macName: String = "Mac"
)

@Serializable
data class YapMacPasteRequest(
    val id: String,
    val text: String,
    val rawText: String,
    val source: String,
    val deviceName: String
)

@Serializable
data class YapMacPasteResponse(
    val pasted: Boolean = false,
    val copied: Boolean = false,
    val reason: String? = null
)

data class DiscoveredMac(
    val serviceName: String,
    val host: String,
    val port: Int,
    val pairingActive: Boolean? = null,
)

/** Android 17+ silently drops LAN traffic from apps that lack ACCESS_LOCAL_NETWORK. */
const val LOCAL_NETWORK_PERMISSION = "android.permission.ACCESS_LOCAL_NETWORK"
private const val LOCAL_NETWORK_BLOCKED =
    "Android is blocking Yap from your Wi-Fi network. Allow \"Nearby devices\" for Yap, then try again."

/** Whether reaching [host] counts as local-network access. VPN addresses (Tailscale) don't. */
fun isLocalNetworkHost(host: String): Boolean {
    val h = host.trim().trim('[', ']').lowercase()
    if (h == "localhost" || h.startsWith("127.")) return false
    if (h.endsWith(".local") || h.startsWith("fe80:") || h.startsWith("fd") && ':' in h) return true
    val o = h.split('.').map { it.toIntOrNull() ?: return false }
    if (o.size != 4) return false
    return o[0] == 10 || (o[0] == 172 && o[1] in 16..31) || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
}

/**
 * Whether [address] is somewhere only a network of yours goes: this phone, a private or link-local
 * range, or a VPN's shared one (Tailscale's 100.64.0.0/10). [onLink] says if it's on the very
 * network this phone is on, which is as good even where that hands out public addresses.
 *
 * Yap and the Mac speak plain HTTP to each other, sealed inside once they're paired, and Android's
 * network_security_config.xml can't express any of these ranges. So this is where it's decided
 * that a PIN, a token or a sync never goes out over the open internet.
 */
internal fun isTrustedForSync(address: InetAddress, onLink: (InetAddress) -> Boolean = { false }): Boolean {
    if (address.isLoopbackAddress || address.isLinkLocalAddress || address.isSiteLocalAddress) return true
    val b = address.address
    val first = b[0].toInt() and 0xff
    if (b.size == 4 && first == 100 && b[1].toInt() and 0xc0 == 0x40) return true
    if (b.size == 16 && first and 0xfe == 0xfc) return true
    return !address.isAnyLocalAddress && !address.isMulticastAddress && onLink(address)
}

@Serializable
private data class YapSyncErrorBody(val error: String = "")

sealed interface SyncActivity {
    data object Idle : SyncActivity
    data object Syncing : SyncActivity
    data class Failed(val message: String) : SyncActivity
}

sealed interface DiscoveryStatus {
    data object Idle : DiscoveryStatus
    data object Scanning : DiscoveryStatus
    data object FinishedEmpty : DiscoveryStatus
    data class Error(val message: String) : DiscoveryStatus
}

class YapMacSyncClient(
    private val context: Context,
    private val repository: YapRepository
) {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    private val nsdManager by lazy {
        context.applicationContext.getSystemService(Context.NSD_SERVICE) as NsdManager
    }

    private val _discovered = MutableStateFlow<List<DiscoveredMac>>(emptyList())
    val discovered: StateFlow<List<DiscoveredMac>> = _discovered.asStateFlow()

    private val _discoveryStatus = MutableStateFlow<DiscoveryStatus>(DiscoveryStatus.Idle)
    val discoveryStatus: StateFlow<DiscoveryStatus> = _discoveryStatus.asStateFlow()

    private val _activity = MutableStateFlow<SyncActivity>(SyncActivity.Idle)
    val activity: StateFlow<SyncActivity> = _activity.asStateFlow()

    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private val nsdExecutor = Executors.newSingleThreadExecutor()
    private val serviceCallbacks = mutableListOf<Any>()

    val deviceName: String
        get() = "${Build.MANUFACTURER} ${Build.MODEL}".trim().ifBlank { "Android" }

    val hasLocalNetworkAccess: Boolean
        get() = Build.VERSION.SDK_INT < 37 ||
            context.checkSelfPermission(LOCAL_NETWORK_PERMISSION) == android.content.pm.PackageManager.PERMISSION_GRANTED

    fun parseHostAndPort(raw: String): Pair<String, Int>? {
        val cleaned = raw.trim()
            .removePrefix("http://")
            .removePrefix("https://")
            .substringBefore("/")
        if (cleaned.isBlank()) return null
        val idx = cleaned.lastIndexOf(':')
        return if (idx > 0 && cleaned.indexOf(':') == idx) {
            val host = cleaned.substring(0, idx).trim()
            val port = cleaned.substring(idx + 1).trim().toIntOrNull() ?: return null
            if (host.isBlank() || port !in 1..65535) null else host to port
        } else {
            cleaned to YAP_SYNC_DEFAULT_PORT
        }
    }

    fun startDiscovery() {
        if (discoveryListener != null) return
        _discoveryStatus.value = DiscoveryStatus.Scanning
        runCatching {
            val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            multicastLock = wm?.createMulticastLock("yap-sync-mdns")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) {}
            override fun onServiceFound(service: NsdServiceInfo) {
                if (!service.serviceType.contains("_yap-sync")) return
                if (Build.VERSION.SDK_INT >= 34) {
                    val cb = object : NsdManager.ServiceInfoCallback {
                        override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {}
                        override fun onServiceUpdated(info: NsdServiceInfo) {
                            val addrs = info.hostAddresses
                            val best = addrs.firstOrNull { it is Inet4Address && !it.isLoopbackAddress }
                                ?: addrs.firstOrNull { !it.isLoopbackAddress }
                                ?: return
                            val host = best.hostAddress?.substringBefore('%') ?: return
                            val port = info.port.takeIf { it > 0 } ?: YAP_SYNC_DEFAULT_PORT
                            upsertDiscovered(DiscoveredMac(info.serviceName, host, port))
                        }
                        override fun onServiceLost() {
                            _discovered.value = _discovered.value.filterNot { it.serviceName == service.serviceName }
                        }
                        override fun onServiceInfoCallbackUnregistered() {}
                    }
                    serviceCallbacks += cb
                    runCatching { nsdManager.registerServiceInfoCallback(service, nsdExecutor, cb) }
                } else {
                    @Suppress("DEPRECATION")
                    nsdManager.resolveService(service, object : NsdManager.ResolveListener {
                        override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
                        override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
                            @Suppress("DEPRECATION")
                            val host = serviceInfo.host?.hostAddress?.substringBefore('%') ?: return
                            val port = serviceInfo.port.takeIf { it > 0 } ?: YAP_SYNC_DEFAULT_PORT
                            upsertDiscovered(DiscoveredMac(serviceInfo.serviceName, host, port))
                        }
                    })
                }
            }

            override fun onServiceLost(service: NsdServiceInfo) {
                _discovered.value = _discovered.value.filterNot { it.serviceName == service.serviceName }
            }

            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                stopDiscovery()
            }

            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                discoveryListener = null
            }
        }
        discoveryListener = listener
        runCatching {
            nsdManager.discoverServices(YAP_SYNC_SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    /**
     * Active LAN sweep on the current Wi-Fi /24 subnet for port 48391.
     * Bypasses mDNS / Android 17 NSD picker quirks and returns live Mac name + pairing status.
     */
    suspend fun scanWifiForMacs(): List<DiscoveredMac> = withContext(Dispatchers.IO) {
        if (!hasLocalNetworkAccess) {
            _discoveryStatus.value = DiscoveryStatus.Error(LOCAL_NETWORK_BLOCKED)
            return@withContext emptyList()
        }
        _discoveryStatus.value = DiscoveryStatus.Scanning
        _discovered.value = emptyList()
        val localIp = localWifiIpv4()
        if (localIp == null) {
            _discoveryStatus.value = DiscoveryStatus.Error("Not connected to Wi-Fi — enter your Mac's Tailscale or LAN IP manually.")
            return@withContext _discovered.value
        }
        val prefix = localIp.substringBeforeLast('.')
        val selfOctet = localIp.substringAfterLast('.').toIntOrNull() ?: -1
        val sem = Semaphore(48)
        val found = coroutineScope {
            (1..254).filter { it != selfOctet }.map { lastOctet ->
                async {
                    sem.withPermit {
                        val candidate = "$prefix.$lastOctet"
                        if (!isPortOpen(candidate, YAP_SYNC_DEFAULT_PORT, timeoutMs = 240)) return@withPermit null
                        val ping = runCatching {
                            val ping = MacRequest("GET", SealedTransport.PING_PATH, connectTimeoutMs = 900, readTimeoutMs = 1_500)
                            json.decodeFromString<YapSyncPing>(textOf(http(ping, candidate, YAP_SYNC_DEFAULT_PORT)))
                        }.getOrNull() ?: return@withPermit null
                        if (!ping.isYap) return@withPermit null
                        DiscoveredMac(
                            serviceName = ping.macName.ifBlank { "Mac" },
                            host = candidate,
                            port = YAP_SYNC_DEFAULT_PORT,
                            pairingActive = ping.pairingActive,
                        )
                    }
                }
            }.awaitAll().filterNotNull()
        }
        found.forEach(::upsertDiscovered)
        if (_discovered.value.isEmpty()) {
            _discoveryStatus.value = DiscoveryStatus.FinishedEmpty
        } else {
            _discoveryStatus.value = DiscoveryStatus.Idle
        }
        _discovered.value
    }

    private fun upsertDiscovered(mac: DiscoveredMac) {
        val current = _discovered.value.filterNot { it.host == mac.host && it.port == mac.port }
        _discovered.value = current + mac
        _discoveryStatus.value = DiscoveryStatus.Idle
    }

    private fun isPortOpen(host: String, port: Int, timeoutMs: Int): Boolean = runCatching {
        Socket().use { s ->
            s.connect(InetSocketAddress(host, port), timeoutMs)
            true
        }
    }.getOrDefault(false)

    private fun localWifiIpv4(): String? = runCatching {
        val interfaces = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
        val preferred = interfaces.sortedBy { if (it.name.startsWith("wlan")) 0 else 1 }
        for (iface in preferred) {
            if (!iface.isUp || iface.isLoopback) continue
            for (addr in iface.inetAddresses.toList()) {
                if (addr is Inet4Address && !addr.isLoopbackAddress && addr.isSiteLocalAddress) {
                    return@runCatching addr.hostAddress
                }
            }
        }
        null
    }.getOrNull()

    fun stopDiscovery() {
        val listener = discoveryListener
        discoveryListener = null
        if (listener != null) {
            runCatching { nsdManager.stopServiceDiscovery(listener) }
        }
        if (Build.VERSION.SDK_INT >= 34) {
            serviceCallbacks.forEach { cb ->
                runCatching { nsdManager.unregisterServiceInfoCallback(cb as NsdManager.ServiceInfoCallback) }
            }
            serviceCallbacks.clear()
        }
        runCatching { multicastLock?.release() }
        multicastLock = null
        if (_discoveryStatus.value == DiscoveryStatus.Scanning) {
            _discoveryStatus.value = DiscoveryStatus.Idle
        }
    }

    suspend fun ping(host: String, port: Int = YAP_SYNC_DEFAULT_PORT): Result<YapSyncPing> =
        withContext(Dispatchers.IO) {
            runCatching {
                val answer = transport.sendOpen(MacRequest("GET", SealedTransport.PING_PATH), host, port)
                val ping = json.decodeFromString<YapSyncPing>(textOf(answer))
                require(ping.isYap) { "Host is not running Yap." }
                ping
            }
        }

    suspend fun pair(host: String, port: Int, pin: String): Result<YapSyncPairResponse> =
        withContext(Dispatchers.IO) {
            runCatching {
                val state = repository.syncState.value
                val req = YapSyncPairRequest(
                    pin = pin.filter { it.isDigit() }.take(6),
                    deviceName = deviceName,
                    deviceId = state.deviceId
                )
                val answer = transport.sendOpen(MacRequest("POST", "/v1/pair", json.encodeToString(req).toByteArray()), host, port)
                val resp = json.decodeFromString<YapSyncPairResponse>(textOf(answer, refused = "Wrong or expired PIN — click Pair iPhone on your Mac for a fresh code."))
                repository.updateSyncState {
                    it.copy(
                        macName = resp.macName,
                        // The address that just worked. The Mac may report a different one (e.g. Tailscale).
                        host = host,
                        port = port,
                        token = resp.token,
                        sealedKey = null,
                        lastErrorMessage = null
                    )
                }
                resp
            }
        }

    suspend fun syncNow(full: Boolean = false): Result<YapSyncResponse> =
        withContext(Dispatchers.IO) {
            val state = repository.syncState.value
            val host = state.host
            val token = state.token
            if (host.isNullOrBlank() || token.isNullOrBlank()) {
                return@withContext Result.failure(IllegalStateException("Not paired with a Mac."))
            }
            _activity.value = SyncActivity.Syncing
            val result = runCatching {
                val settings = repository.settings.value
                val payload = YapSyncPayload(
                    deviceId = state.deviceId,
                    deviceName = deviceName,
                    since = if (full) 0.0 else (state.lastSyncedAtSeconds ?: 0.0),
                    dictations = repository.history.value.map {
                        YapSyncDictationWire(
                            id = it.id,
                            text = it.formattedText,
                            rawText = it.rawText,
                            createdAt = it.createdAtMillis / 1000.0,
                            source = it.source.wireValue,
                            wordCount = it.wordCount
                        )
                    },
                    vocabulary = settings.vocabulary.map {
                        YapSyncVocabularyWire(
                            id = it.id,
                            spoken = it.spokenForm,
                            replacement = it.replacement,
                            updatedAt = it.updatedAtSeconds,
                            deleted = it.isDeleted
                        )
                    },
                    snippets = settings.snippets.map {
                        YapSyncSnippetWire(
                            id = it.id,
                            trigger = it.trigger,
                            expansion = it.expansion,
                            updatedAt = it.updatedAtSeconds,
                            deleted = it.isDeleted
                        )
                    },
                    ambientTurns = repository.turns.value.map {
                        YapSyncAmbientTurnWire(
                            id = it.id,
                            speaker = it.speaker,
                            text = it.text,
                            timestamp = it.timestampMillis / 1000.0,
                            source = it.source.wireValue
                        )
                    }
                )
                val request = MacRequest("POST", "/v1/sync", json.encodeToString(payload).toByteArray())
                val resp = json.decodeFromString<YapSyncResponse>(textOf(transport.send(request, token, host, state.port)))
                repository.mergeSyncResponse(resp)
                resp
            }
            _activity.value = result.fold(
                onSuccess = { SyncActivity.Idle },
                onFailure = { err ->
                    val msg = err.message ?: "Couldn't reach Mac"
                    repository.updateSyncState { it.copy(lastErrorMessage = msg) }
                    SyncActivity.Failed(msg)
                }
            )
            result
        }

    suspend fun pasteToMac(item: YapDictationItem): Result<YapMacPasteResponse> =
        withContext(Dispatchers.IO) {
            val state = repository.syncState.value
            val host = state.host
            val token = state.token
            if (host.isNullOrBlank() || token.isNullOrBlank()) {
                return@withContext Result.failure(IllegalStateException("Not paired"))
            }
            runCatching {
                val req = YapMacPasteRequest(
                    id = item.id,
                    text = item.formattedText,
                    rawText = item.rawText,
                    source = item.source.wireValue,
                    deviceName = deviceName
                )
                val request = MacRequest("POST", "/v1/paste", json.encodeToString(req).toByteArray())
                json.decodeFromString<YapMacPasteResponse>(textOf(transport.send(request, token, host, state.port)))
            }
        }

    /** Whether the paired Mac would read a dictation for this phone right now. Blocking. */
    internal fun canDictate(): Boolean {
        val state = repository.syncState.value
        val host = state.host?.takeIf { state.isPaired } ?: return false
        return runCatching {
            val ping = MacRequest("GET", SealedTransport.PING_PATH, connectTimeoutMs = 800, readTimeoutMs = 1_200)
            json.decodeFromString<YapSyncPing>(textOf(transport.sendOpen(ping, host, state.port))).run { isYap && computeAvailable }
        }.getOrDefault(false)
    }

    /** Ask the paired Mac something and wait for the answer. Blocking. */
    internal fun ask(path: String, body: String, timeoutMs: Int): String {
        val state = repository.syncState.value
        val token = checkNotNull(state.token) { "Not paired with a Mac." }
        val host = checkNotNull(state.host) { "Not paired with a Mac." }
        val request = MacRequest("POST", path, body.toByteArray(), connectTimeoutMs = 1_500, readTimeoutMs = timeoutMs)
        return textOf(transport.send(request, token, host, state.port))
    }

    /** The Mac moved to a new address on this Wi-Fi: point at it again without re-pairing. */
    suspend fun findPairedMacAgain(): Boolean {
        val name = repository.syncState.value.macName ?: return false
        val mac = scanWifiForMacs().firstOrNull { it.serviceName == name } ?: return false
        repository.updateSyncState { it.copy(host = mac.host, port = mac.port, lastErrorMessage = null) }
        return syncNow().isSuccess
    }

    fun unpair() {
        repository.updateSyncState {
            it.copy(
                macName = null,
                host = null,
                token = null,
                sealedKey = null,
                lastSyncedAtSeconds = null,
                lastErrorMessage = null
            )
        }
        _activity.value = SyncActivity.Idle
    }

    // ---------- the wire ----------

    private val transport = SealedTransport(
        http = { request, host, port -> http(request, host, port) },
        pins = object : SealPins {
            override fun has(keyName: String) = repository.syncState.value.sealedKey == keyName
            override fun keep(keyName: String) {
                val token = repository.syncState.value.token ?: return
                // Paired again in the meantime: this key is history.
                if (SealedSync.Keys(token).name != keyName) return
                if (!repository.keepSealed(token, keyName)) {
                    throw MacSyncException("Yap couldn't save that your Mac encrypts, so nothing was sent. Check this phone's free storage.")
                }
            }
        }
    )

    /** [address] is on a network one of this phone's own interfaces is on, mobile data aside. */
    private fun isOnLink(address: InetAddress): Boolean = runCatching {
        NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isPointToPoint }.flatMap { it.interfaceAddresses }.any { own ->
            val a = own.address.address
            val b = address.address
            val bits = own.networkPrefixLength.toInt()
            a.size == b.size && bits in 8..a.size * 8 && (0 until bits).all { i -> (a[i / 8].toInt() xor b[i / 8].toInt()) shr (7 - i % 8) and 1 == 0 }
        }
    }.getOrDefault(false)

    private fun requireTrusted(host: String) {
        val addresses = try {
            InetAddress.getAllByName(host.trim('[', ']'))
        } catch (e: UnknownHostException) {
            throw IllegalStateException("Couldn't find \"$host\" — check the address, and that both devices are on the same Wi-Fi or Tailscale.", e)
        }
        check(addresses.all { isTrustedForSync(it, ::isOnLink) }) {
            "\"$host\" is on the public internet. Yap only connects to your Mac over your own network or Tailscale."
        }
    }

    /** One request, one answer, whatever its status. */
    private fun http(request: MacRequest, host: String, port: Int): MacAnswer {
        check(hasLocalNetworkAccess || !isLocalNetworkHost(host)) { LOCAL_NETWORK_BLOCKED }
        requireTrusted(host)
        val conn = (URL("http://$host:$port${request.path}").openConnection() as HttpURLConnection).apply {
            requestMethod = request.method
            // The Mac never redirects, and nothing else gets to send a token somewhere new.
            instanceFollowRedirects = false
            connectTimeout = request.connectTimeoutMs
            readTimeout = request.readTimeoutMs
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

    /** What the Mac answered, or why it wouldn't. */
    private fun textOf(answer: MacAnswer, refused: String = "Your Mac no longer knows this phone. Unpair here, then pair again."): String {
        val text = String(answer.body, Charsets.UTF_8)
        if (answer.status in 200..299) return text
        val said = runCatching { json.decodeFromString<YapSyncErrorBody>(text).error }.getOrNull()?.takeIf { it.isNotBlank() && it != "Unauthorized" }
        throw IllegalStateException(
            said ?: when (answer.status) {
                401 -> refused
                403 -> "Pairing isn't active on your Mac — click Pair iPhone first."
                else -> "Mac returned HTTP ${answer.status}"
            }
        )
    }
}
