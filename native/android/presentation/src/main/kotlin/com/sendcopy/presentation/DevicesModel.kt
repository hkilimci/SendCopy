package com.sendcopy.presentation

import com.sendcopy.domain.JoinRequest
import com.sendcopy.domain.Peer
import com.sendcopy.domain.PairingWords
import com.sendcopy.domain.RelayAddress
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Another device that this phone can send to. */
data class PeerRow(val id: String, val name: String, val detail: String, val isOnline: Boolean, val isPhone: Boolean = false) {
    internal constructor(peer: Peer) : this(
        peer.id, peer.name, if (peer.isOnline) Texts.platform(peer.platform) else "${Texts.platform(peer.platform)} · offline", peer.isOnline,
        peer.platform.lowercase() in setOf("android", "ios"),
    )
}

data class ConnectionUi(
    val text: String,
    val isOnline: Boolean,
    /** The user wants a connection. The button then says Disconnect, also while the phone is offline. */
    val isWanted: Boolean,
)

/** The group of this phone. */
sealed interface GroupUi {
    /** The group is known only while the phone is connected. */
    data object Unknown : GroupUi
    data object None : GroupUi
    /** A member of the group must accept this phone first. */
    data class Waiting(val pairingCode: String) : GroupUi
    data class Member(val pairingCode: String, val peers: List<PeerRow>) : GroupUi
}

/** A device that wants to join the group. */
data class JoinRow(val id: String, val name: String, val detail: String) {
    internal constructor(request: JoinRequest) : this(request.deviceId, request.name, Texts.platform(request.platform))
}

/** The connection to the relay, and the group of this phone. */
class DevicesModel internal constructor(
    private val session: RelaySession,
    private val activity: Activity,
    scope: CoroutineScope,
) {
    // Text fields have a state of their own, because a delayed one would move the cursor while the user types.
    private val server = MutableStateFlow(session.settings.value.run { ownServer.ifEmpty { this.server.takeIf { it != RelayAddress.SENDCOPY }.orEmpty() } })
    private val ownRelay = MutableStateFlow(session.settings.value.server.let { it.isNotEmpty() && it != RelayAddress.SENDCOPY })
    private val words = List(PairingWords.COUNT) { MutableStateFlow("") }

    /** False uses the relay of SendCopy. */
    val usesOwnRelay: StateFlow<Boolean> = ownRelay.asStateFlow()
    /** The address of the own relay. */
    val serverInput: StateFlow<String> = server.asStateFlow()
    /** What the settings call the current relay. */
    val relayName: StateFlow<String> = scope.derive(session.relay) {
        session.relay.value.orEmpty().let { if (it == RelayAddress.SENDCOPY) "SendCopy" else it.substringAfter("://") }
    }
    /** The boxes for the words of a pairing code. */
    val pairingInputs: List<StateFlow<String>> = words.map { it.asStateFlow() }

    val connection: StateFlow<ConnectionUi> = scope.derive(session.state, session.relay) {
        val isWanted = session.relay.value != null
        val text = when (session.state.value) {
            ConnectionState.Online -> "Connected"
            ConnectionState.Connecting -> "Connecting…"
            ConnectionState.Reconnecting -> "Connection lost. Reconnecting…"
            ConnectionState.Disconnected -> if (isWanted) "Offline. SendCopy tries again." else "Not connected"
        }
        ConnectionUi(text, session.state.value == ConnectionState.Online, isWanted)
    }

    val group: StateFlow<GroupUi> = scope.derive(session.state, session.pairingCode, session.joining, session.peers) {
        val code = session.pairingCode.value
        val joining = session.joining.value
        when {
            session.state.value != ConnectionState.Online -> GroupUi.Unknown
            code != null -> GroupUi.Member(code, session.peers.value.map(::PeerRow))
            joining != null -> GroupUi.Waiting(joining)
            else -> GroupUi.None
        }
    }

    /** Devices that wait for the answer of a member. */
    val requests: StateFlow<List<JoinRow>> = scope.derive(session.joinRequests) { session.joinRequests.value.map(::JoinRow) }

    val canJoin: StateFlow<Boolean> = scope.derive(*words.toTypedArray(), activity.current) { pairing.isComplete && activity.current.value == null }

    fun useOwnRelay(isOwn: Boolean) {
        ownRelay.value = isOwn
    }

    fun typeServer(text: String) {
        server.value = text
    }

    private var pairing
        get() = PairingWords(words.map { it.value })
        set(value) = value.words.forEachIndexed { i, word -> words[i].value = word }

    /** Returns the box for the next word, or null while the user still types this one. */
    fun typeWord(box: Int, text: String): Int? {
        val typed = pairing.typed(text, box)
        pairing = typed.words
        return typed.next
    }

    /** The user scanned the QR code of another device. */
    fun scanned(text: String) {
        pairing = PairingWords.parse(text) ?: return activity.note("This is not a pairing code of SendCopy.")
        joinGroup()
    }

    fun connect() = activity.run("Connecting…", "Connected.") {
        if (ownRelay.value) {
            session.connect(server.value)
            // Shows the spelling that the session uses.
            server.value = session.settings.value.ownServer
        } else session.connect(RelayAddress.SENDCOPY)
    }

    fun disconnect() = activity.run("Disconnecting…", "Disconnected.") { session.disconnect() }
    fun createGroup() = activity.run("Creating a group…", "Enter the pairing code on your other device, then accept it here.") { session.createGroup() }
    fun leaveGroup() = activity.run("Leaving the group…", "This phone left the group.") { session.leaveGroup() }

    fun joinGroup() {
        val typed = pairing
        if (!typed.isComplete) return
        activity.run("Joining the group…") {
            val isMember = session.joinGroup(typed.code)
            pairing = PairingWords()
            activity.note(if (isMember) "This phone joined the group." else "Accept this phone on any device of the group.")
        }
    }

    fun cancelJoin() = activity.run("Cancelling…", "Request cancelled.") { session.cancelJoin() }

    /** Lets a device into the group, or refuses it. */
    fun answer(id: String, accept: Boolean) {
        val request = session.joinRequests.value.find { it.deviceId == id }
        // A notification can show a request that another member already answered.
        if (request == null) return activity.note("This request is no longer waiting.")
        activity.attempt(if (accept) "${request.name} can join now." else "${request.name} was declined.") { session.answerJoin(request, accept) }
    }

    fun remove(id: String) {
        val peer = session.peers.value.find { it.id == id } ?: return
        activity.run("Removing ${peer.name}…", "${peer.name} was removed.") { session.removeDevice(peer) }
    }
}
