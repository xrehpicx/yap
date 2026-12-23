package com.yapdictate.android.meeting

import android.content.Context
import android.os.Build
import android.util.Log
import com.google.android.gms.nearby.Nearby
import com.google.android.gms.nearby.connection.AdvertisingOptions
import com.google.android.gms.nearby.connection.ConnectionInfo
import com.google.android.gms.nearby.connection.ConnectionLifecycleCallback
import com.google.android.gms.nearby.connection.ConnectionOptions
import com.google.android.gms.nearby.connection.ConnectionResolution
import com.google.android.gms.nearby.connection.ConnectionType
import com.google.android.gms.nearby.connection.ConnectionsStatusCodes
import com.google.android.gms.nearby.connection.DiscoveredEndpointInfo
import com.google.android.gms.nearby.connection.DiscoveryOptions
import com.google.android.gms.nearby.connection.EndpointDiscoveryCallback
import com.google.android.gms.nearby.connection.Payload
import com.google.android.gms.nearby.connection.PayloadCallback
import com.google.android.gms.nearby.connection.PayloadTransferUpdate
import com.google.android.gms.nearby.connection.Strategy
import com.yapdictate.android.core.YapRepository
import com.yapdictate.android.speech.YapSpeakers
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

data class NearbyPhone(val id: String, val name: String)

sealed interface LinkState {
    data object Off : LinkState
    data class Searching(val phones: List<NearbyPhone> = emptyList()) : LinkState
    data class Connecting(val name: String) : LinkState
    /** Both phones show [digits]; matching digits mean nobody is sitting in between. */
    data class Confirm(val name: String, val digits: String, val accepted: Boolean = false) : LinkState
    data class Connected(val name: String) : LinkState
    data class Failed(val message: String) : LinkState
}

/** What the two phones say to each other. */
@Serializable
sealed interface MeetingMessage {
    /** [voice] is the owner's voiceprint, so the other phone can label them. Never stored there. */
    @Serializable @SerialName("hello")
    data class Hello(val name: String, val voice: List<Float>? = null) : MeetingMessage
    @Serializable @SerialName("ping")
    data class Ping(val t0: Long) : MeetingMessage
    @Serializable @SerialName("pong")
    data class Pong(val t0: Long, val t1: Long) : MeetingMessage
    @Serializable @SerialName("turn")
    data class Turn(
        val id: String, val text: String, val startMs: Long, val endMs: Long,
        val loudness: Float, val speaker: String? = null, val owner: Boolean = false,
    ) : MeetingMessage

    companion object {
        private val json = Json { ignoreUnknownKeys = true; classDiscriminator = "t" }
        fun encode(m: MeetingMessage): ByteArray = json.encodeToString(serializer(), m).toByteArray()
        fun decode(b: ByteArray): MeetingMessage? = runCatching { json.decodeFromString(serializer(), b.decodeToString()) }.getOrNull()
    }
}

/**
 * What this phone may tell the other one. Your words and your voiceprint only go out while you're
 * in a meeting; being linked, or listening just for yourself, isn't enough. With Privacy Lock on
 * nothing goes out at all.
 */
internal fun maySend(m: MeetingMessage, meetingOpen: Boolean, locked: Boolean): Boolean = when {
    locked -> false
    m is MeetingMessage.Turn -> meetingOpen
    m is MeetingMessage.Hello -> m.voice == null || meetingOpen
    else -> true
}

/** Best guess at how far ahead the other phone's clock is, from the quickest round trip. */
class ClockOffset {
    private var bestRtt = Long.MAX_VALUE
    var offsetMs = 0L
        private set

    fun sample(t0: Long, t1: Long, t2: Long) {
        val rtt = t2 - t0
        if (rtt < 0 || rtt >= bestRtt) return
        bestRtt = rtt
        offsetMs = t1 - (t0 + rtt / 2)
    }

    fun toLocal(theirs: Long) = theirs - offsetMs
}

/**
 * Two phones, one transcript. Google's Nearby Connections finds the other phone over Bluetooth and
 * Wi-Fi (no internet or shared network needed) and encrypts the link. Yap is only visible to other
 * phones while the sharing sheet is open.
 */
class YapMeetingLink(
    private val context: Context,
    private val repository: YapRepository,
    private val scope: CoroutineScope,
) {
    private val client by lazy { Nearby.getConnectionsClient(context) }
    private val _state = MutableStateFlow<LinkState>(LinkState.Off)
    val state: StateFlow<LinkState> = _state.asStateFlow()

    private var peerId: String? = null
    private var peerName = "Other phone"
    private var peerVoice = false
    private var clock = ClockOffset()
    private var timeline = newTimeline()

    val isConnected: Boolean get() = _state.value is LinkState.Connected
    private val isLocked: Boolean get() = repository.settings.value.privacyLockEnabled
    /** Connected, in a meeting, and not locked: what's heard goes to both phones. */
    val isSharing: Boolean get() = isConnected && repository.isMeetingOpen

    val myName: String
        get() = repository.settings.value.ownerName.trim().ifEmpty { Build.MODEL }

    private fun newTimeline() = MeetingTimeline(
        peerName = { peerName },
        myName = { myName },
        myVoiceKnown = { YapSpeakers.ownerVoice() != null },
        peerVoiceKnown = { peerVoice },
    )

    // ---- finding each other ----

    fun open() {
        if (_state.value is LinkState.Connected || _state.value is LinkState.Searching) return
        if (isLocked) {
            _state.value = LinkState.Failed("Privacy Lock is on. Turn it off in Settings to share a meeting.")
            return
        }
        _state.value = LinkState.Searching()
        client.startAdvertising(
            myName, SERVICE_ID, lifecycle,
            AdvertisingOptions.Builder().setStrategy(STRATEGY).setConnectionType(ConnectionType.NON_DISRUPTIVE).build()
        ).addOnSuccessListener { Log.d(TAG, "visible to nearby phones") }.addOnFailureListener(::failed)
        client.startDiscovery(SERVICE_ID, discovery, DiscoveryOptions.Builder().setStrategy(STRATEGY).build())
            .addOnSuccessListener { Log.d(TAG, "looking for nearby phones") }.addOnFailureListener(::failed)
    }

    /** Sheet closed: go invisible. An established link stays up. */
    fun close() {
        client.stopAdvertising()
        client.stopDiscovery()
        if (!isConnected) {
            client.stopAllEndpoints()
            _state.value = LinkState.Off
        }
    }

    fun connect(phone: NearbyPhone) {
        if (isLocked) return
        _state.value = LinkState.Connecting(phone.name)
        client.requestConnection(
            myName, phone.id, lifecycle,
            ConnectionOptions.Builder().setConnectionType(ConnectionType.NON_DISRUPTIVE).build()
        ).addOnFailureListener(::failed)
    }

    fun confirm(matches: Boolean) {
        val id = peerId ?: return
        val s = _state.value as? LinkState.Confirm ?: return
        if (matches && !isLocked) {
            _state.value = s.copy(accepted = true)
            client.acceptConnection(id, payloads).addOnFailureListener(::failed)
        } else {
            client.rejectConnection(id)
            _state.value = LinkState.Failed("Not connected. The codes have to match on both phones.")
        }
    }

    fun disconnect() {
        client.stopAllEndpoints()
        ended()
        _state.value = LinkState.Off
    }

    private fun failed(e: Exception) {
        Log.w(TAG, "nearby failed", e)
        if (isConnected) return
        val code = (e as? com.google.android.gms.common.api.ApiException)?.statusCode
        _state.value = LinkState.Failed(
            when (code) {
                in 8029..8039 -> "Yap needs the \"Nearby devices\" permission for this."
                ConnectionsStatusCodes.STATUS_RADIO_ERROR -> "Turn on Bluetooth and Wi-Fi, then try again."
                ConnectionsStatusCodes.STATUS_ENDPOINT_UNKNOWN, ConnectionsStatusCodes.STATUS_ENDPOINT_IO_ERROR -> "That phone went out of reach. Try again."
                else -> "Couldn't connect (${code ?: e.javaClass.simpleName}). Try again."
            }
        )
    }

    private fun ended() {
        peerId = null
        peerVoice = false
        YapSpeakers.clearGuest()
    }

    private val discovery = object : EndpointDiscoveryCallback() {
        override fun onEndpointFound(id: String, info: DiscoveredEndpointInfo) {
            val s = _state.value as? LinkState.Searching ?: return
            _state.value = s.copy(phones = s.phones.filterNot { it.id == id } + NearbyPhone(id, info.endpointName))
        }
        override fun onEndpointLost(id: String) {
            val s = _state.value as? LinkState.Searching ?: return
            _state.value = s.copy(phones = s.phones.filterNot { it.id == id })
        }
    }

    private val lifecycle = object : ConnectionLifecycleCallback() {
        override fun onConnectionInitiated(id: String, info: ConnectionInfo) {
            if (isConnected || isLocked) {
                client.rejectConnection(id)
                return
            }
            peerId = id
            peerName = info.endpointName
            _state.value = LinkState.Confirm(info.endpointName, info.authenticationDigits)
        }

        override fun onConnectionResult(id: String, result: ConnectionResolution) {
            when (result.status.statusCode) {
                ConnectionsStatusCodes.STATUS_OK -> {
                    if (isLocked) return disconnect()
                    client.stopAdvertising()
                    client.stopDiscovery()
                    clock = ClockOffset()
                    timeline = newTimeline()
                    _state.value = LinkState.Connected(peerName)
                    sayHello()
                    scope.launch {
                        repeat(6) {
                            send(MeetingMessage.Ping(System.currentTimeMillis()))
                            delay(400)
                        }
                    }
                }
                ConnectionsStatusCodes.STATUS_CONNECTION_REJECTED -> _state.value = LinkState.Failed("The other phone said no.")
                else -> _state.value = LinkState.Failed("Couldn't connect. Try again.")
            }
        }

        override fun onDisconnected(id: String) {
            if (id != peerId) return
            val name = peerName
            ended()
            _state.value = LinkState.Failed("$name disconnected. Your notes so far are saved.")
        }
    }

    // ---- talking ----

    /** On connecting, and again with your voice once there's a meeting for it to be told apart in. */
    private fun sayHello() = send(MeetingMessage.Hello(myName, YapSpeakers.ownerVoice().takeIf { repository.isMeetingOpen }))

    private fun send(m: MeetingMessage) {
        if (!maySend(m, repository.isMeetingOpen, isLocked)) return
        peerId?.let { client.sendPayload(it, Payload.fromBytes(MeetingMessage.encode(m))) }
    }

    private val payloads = object : PayloadCallback() {
        override fun onPayloadTransferUpdate(id: String, update: PayloadTransferUpdate) {}
        override fun onPayloadReceived(id: String, payload: Payload) {
            if (id != peerId || isLocked || payload.type != Payload.Type.BYTES) return
            when (val m = payload.asBytes()?.let(MeetingMessage::decode) ?: return) {
                is MeetingMessage.Hello -> {
                    peerName = m.name.ifBlank { peerName }
                    peerVoice = m.voice != null
                    _state.value = LinkState.Connected(peerName)
                    m.voice?.let { v ->
                        YapSpeakers.setGuest(peerName, v)?.let { (key, old) -> repository.renameSpeaker(key, old, peerName) }
                    }
                }
                is MeetingMessage.Ping -> send(MeetingMessage.Pong(m.t0, System.currentTimeMillis()))
                is MeetingMessage.Pong -> clock.sample(m.t0, m.t1, System.currentTimeMillis())
                is MeetingMessage.Turn -> {
                    // Only while you're in the meeting too: nobody else can start notes on your phone.
                    if (!isSharing) return
                    val h = Heard(m.id, m.text, clock.toLocal(m.startMs), clock.toLocal(m.endMs), m.loudness, m.speaker, m.owner)
                    apply(timeline.remote(h), h.endMs, null)
                }
            }
        }
    }

    /** An utterance finished on this phone. Shares it and saves the merged result. */
    fun localTurn(h: Heard, label: String, speakerKey: String?) {
        if (!isSharing) return
        send(MeetingMessage.Turn(h.id, h.text, h.startMs, h.endMs, h.loudness, h.speaker, h.owner))
        apply(timeline.local(h, label), h.endMs, speakerKey)
    }

    private fun apply(action: MeetingTimeline.Action, at: Long, speakerKey: String?) {
        when (action) {
            is MeetingTimeline.Action.Add ->
                timeline.added(repository.addTurn(action.text, action.speaker, timestampMillis = at, speakerKey = speakerKey).id)
            is MeetingTimeline.Action.Revise -> repository.updateTurn(action.turnId) {
                it.copy(text = action.text, speaker = action.speaker, speakerKey = it.speakerKey ?: speakerKey)
            }
            MeetingTimeline.Action.Ignore -> Unit
        }
    }

    init {
        // Privacy Lock hangs up, whatever the link was doing.
        scope.launch {
            repository.settings.map { it.privacyLockEnabled }.distinctUntilChanged().collect { locked ->
                if (!locked || _state.value == LinkState.Off) return@collect
                client.stopAdvertising()
                client.stopDiscovery()
                disconnect()
            }
        }
        scope.launch { repository.activeMeetingStartedAt.collect { if (isSharing) sayHello() } }
    }

    private companion object {
        const val TAG = "YapMeetingLink"
        const val SERVICE_ID = "com.yapdictate.android.meeting.v1"
        val STRATEGY: Strategy = Strategy.P2P_POINT_TO_POINT
    }
}
