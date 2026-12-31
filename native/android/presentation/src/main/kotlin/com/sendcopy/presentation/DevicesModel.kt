package com.sendcopy.presentation

import com.sendcopy.domain.DeviceGroup
import com.sendcopy.domain.Newcomer
import com.sendcopy.domain.PairingWords
import com.sendcopy.domain.Peer
import com.sendcopy.domain.RelayAddress
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.CoreFailure
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Another device that this phone can send to. */
data class PeerRow(val id: String, val name: String, val detail: String, val isOnline: Boolean, val isPhone: Boolean = false) {
    internal constructor(peer: Peer) : this(
        peer.id, peer.name, "${Texts.platform(peer.platform)}${if (peer.isOnline) "" else " · offline"}", peer.isOnline,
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
    /** The phone is not connected, so nobody can be reached. */
    data class Unknown(/** The user can leave the group without the relay. */ val canForget: Boolean = false) : GroupUi
    data object None : GroupUi
    data class Member(
        val peers: List<PeerRow>,
        /** Why nothing can be sent to the group now. */
        val problem: String? = null,
    ) : GroupUi
}

/** A device that has just joined the group. */
data class NewcomerRow(
    val id: String,
    val text: String,
    /** This phone added it. */
    val canUndo: Boolean,
) {
    internal constructor(device: Newcomer) : this(device.id, "${device.name} joined your group." + device.addedBy?.let { " $it added it." }.orEmpty(), device.addedBy == null)
}

/** A question that the user has to answer before SendCopy goes on. */
data class DeviceQuestion(val title: String, val text: String, val button: String)

/** The connection to the relay, and the group of this phone. */
class DevicesModel internal constructor(
    private val session: RelaySession,
    private val activity: Activity,
    private val meetings: MeetingsModel,
    scope: CoroutineScope,
) {
    // Text fields have a state of their own, because a delayed one would move the cursor while the user types.
    private val server = MutableStateFlow(session.settings.value.run { ownServer.ifEmpty { this.server.takeIf { it != RelayAddress.SENDCOPY }.orEmpty() } })
    private val ownRelay = MutableStateFlow(session.settings.value.server.let { it.isNotEmpty() && it != RelayAddress.SENDCOPY })
    private val canForget = MutableStateFlow(false)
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

    val group: StateFlow<GroupUi> = scope.derive(session.state, session.devices.list) {
        val group = session.devices.list.value.group
        when {
            session.state.value != ConnectionState.Online -> GroupUi.Unknown(canForget = session.state.value == ConnectionState.Reconnecting && group != null)
            group != null -> GroupUi.Member(group.members.map(::PeerRow), problem(group))
            else -> GroupUi.None
        }
    }

    /** Devices that joined the group since the user last looked. */
    val newcomers: StateFlow<List<NewcomerRow>> = scope.derive(session.devices.newcomers) { session.devices.newcomers.value.map(::NewcomerRow) }

    /** Null when there is nothing to ask. */
    val question: StateFlow<DeviceQuestion?> = scope.derive(session.isDamaged, canForget) {
        when {
            session.isDamaged.value -> DeviceQuestion("Start again as a new device?", "SendCopy cannot open the keys of this device. It then has to join its group again. Your history stays.", "Start again")
            canForget.value -> DeviceQuestion("The relay did not answer", "Forget the group only on this device?", "Forget")
            else -> null
        }
    }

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

    fun connect() = activity.run("Connecting…", "Connected.") {
        if (ownRelay.value) {
            session.connect(server.value)
            // Shows the spelling that the session uses.
            server.value = session.settings.value.ownServer
        } else session.connect(RelayAddress.SENDCOPY)
    }

    fun disconnect() = activity.run("Disconnecting…", "Disconnected.") { session.disconnect() }
    fun createGroup() = activity.run("Creating a group…", "Your group is ready. Add your other devices now.") { session.devices.createGroup() }

    fun leaveGroup() = activity.run("Leaving the group…", "This phone left the group.") {
        try {
            session.devices.leaveGroup()
        } catch (failure: CoreFailure) {
            canForget.value = true
            throw failure
        }
    }

    /** For a relay that does not answer. It asks first. */
    fun forgetGroup() {
        canForget.value = true
    }

    /** The answer to [question]. */
    fun answer(isYes: Boolean) {
        val isDamaged = session.isDamaged.value
        if (!isDamaged) canForget.value = false
        when {
            isDamaged && isYes -> activity.run("Starting again…", "This is a new device now.") { session.startAgain() }
            // Another attempt would end with the same question.
            isDamaged -> activity.attempt { session.disconnect() }
            isYes -> activity.run("Forgetting the group…", "This phone forgot the group.") { session.devices.forgetGroup() }
        }
    }

    /** Asks to join the group with the typed words. */
    fun joinGroup() {
        val typed = pairing
        if (typed.isComplete) meetings.enter(typed.code) { pairing = PairingWords() }
    }

    fun undo(id: String) {
        val device = session.devices.newcomers.value.find { it.id == id } ?: return
        activity.run("Removing ${device.name}…", "${device.name} was removed.") { session.devices.undoJoin(device) }
    }

    /** The user has seen it. */
    fun dismiss(id: String) {
        session.devices.newcomers.value.find { it.id == id }?.let(session.devices::dismiss)
    }

    fun remove(id: String) {
        val peer = session.devices.list.value.group?.members?.find { it.id == id } ?: return
        activity.run("Removing ${peer.name}…", "${peer.name} was removed.") { session.devices.remove(peer) }
    }

    private companion object {
        fun problem(group: DeviceGroup): String? {
            val warning = group.warning ?: return if (group.isStopped) "Checking the group…" else null
            return warning.deviceName?.let { "$it knows a different version of this group, so nothing is sent. Leave the group on one of the two devices and join again." }
                ?: "The devices of this group do not agree on its members, so nothing is sent. Leave the group and join again."
        }
    }
}
