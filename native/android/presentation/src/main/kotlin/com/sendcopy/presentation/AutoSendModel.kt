package com.sendcopy.presentation

import com.sendcopy.domain.Delivery
import com.sendcopy.domain.Peer
import com.sendcopy.domain.PhoneNotice
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.RelaySession
import com.sendcopy.session.TestAnswer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** What Android allows SendCopy for the verification codes. */
data class CodeAccess(
    /** SendCopy sees the notifications of other apps. */
    val canRead: Boolean = false,
    /** Android 15 and later hide the codes from an app that is paired with no computer. */
    val needsPairing: Boolean = false,
    val isPaired: Boolean = false,
) {
    val isComplete get() = canRead && (isPaired || !needsPairing)
}

/** A computer of the group. */
data class ComputerRow(val id: String, val name: String, val detail: String, val isChosen: Boolean) {
    internal constructor(peer: Peer, isChosen: Boolean) : this(peer.id, peer.name, PeerRow(peer).detail, isChosen)
}

data class AutoSendUi(
    val isOn: Boolean,
    /** For the settings. */
    val summary: String,
    val computers: List<ComputerRow>,
    /** Why there is no computer to choose. */
    val hint: String?,
    val canTest: Boolean,
)

/** The setting "Send verification codes". */
class AutoSendModel internal constructor(private val session: RelaySession, private val activity: Activity, scope: CoroutineScope, access: StateFlow<CodeAccess>) {
    private val asking = MutableStateFlow(false)
    private val testAnswers = MutableStateFlow(emptyList<String>())

    /** The user has to know what SendCopy reads before it is allowed to read it. */
    val asks: StateFlow<Boolean> = asking.asStateFlow()
    val access: StateFlow<CodeAccess> = access
    /** What the computers said to the last test code. */
    val answers: StateFlow<List<String>> = testAnswers.asStateFlow()

    val state: StateFlow<AutoSendUi> = scope.derive(session.settings, session.devices.list, session.state, access, activity.current) {
        val settings = session.settings.value
        val group = session.devices.list.value.group
        val isOnline = session.state.value == ConnectionState.Online
        val computers = group?.members.orEmpty().filter { it.isComputer }.map { ComputerRow(it, it.id in settings.codeReceivers) }
        AutoSendUi(
            settings.sendsCodes,
            when {
                !settings.sendsCodes -> "Off"
                settings.codeReceivers.isEmpty() || !access.value.isComplete -> "Not ready"
                else -> "On"
            },
            computers,
            when {
                computers.isNotEmpty() -> null
                !isOnline -> "Your computers appear when SendCopy is connected."
                group == null -> "Connect your computer with this phone in Devices first."
                else -> "Your group has no Mac and no Windows PC."
            },
            isOnline && computers.any { it.isChosen } && activity.current.value == null,
        )
    }

    fun turn(isOn: Boolean) {
        testAnswers.value = emptyList()
        if (isOn) asking.value = true else change(isOn = false)
    }

    /** The answer to the explanation. */
    fun agree(isAgreed: Boolean) {
        asking.value = false
        if (isAgreed) change(isOn = true)
    }

    fun choose(id: String, isChosen: Boolean) =
        activity.attempt { session.changeSettings { it.copy(codeReceivers = if (isChosen) it.codeReceivers + id else it.codeReceivers - id) } }

    fun test() {
        testAnswers.value = emptyList()
        activity.run("Sending a test code…") { testAnswers.value = session.autoSend.test().map(::describe) }
    }

    /** Returns when the code of a notification is sent or given up, or when there is none. */
    suspend fun take(notice: PhoneNotice, apps: Set<String>, appName: String) = session.autoSend.take(notice, apps, appName)

    private fun change(isOn: Boolean) = activity.attempt { session.changeSettings { it.copy(sendsCodes = isOn) } }

    private fun describe(answer: TestAnswer) = when (answer.state) {
        Delivery.Received -> "The code is on ${answer.deviceName}."
        Delivery.Offline -> "${answer.deviceName} is offline. Open SendCopy there."
        else -> "No answer. In SendCopy on ${answer.deviceName}, open Devices and turn on “Verification codes” for this phone."
    }

    companion object {
        const val HELP = "The code of a message arrives on the clipboard of your computer by itself."
        const val DISCLOSURE = "SendCopy reads the notifications of your messages app to find verification codes, also while SendCopy is closed.\n\n" +
            "Only the code, the name of its sender and the name of the app go to the computers that you choose. They are encrypted end to end. " +
            "The rest stays on this phone, and SendCopy does not keep it."
        const val PAIRING_HELP = "Android shows codes only to an app that is paired with a computer. On the computer, open the Bluetooth settings and leave them open. " +
            "SendCopy for Mac and Windows has a button for that under Devices. Then choose the computer here."
        const val ACCESS_HELP = "Android opens a page where you allow SendCopy to read notifications. If the switch is grey, open the app info, tap ⋮ and then “Allow restricted settings”."
        const val TEST_HELP = "Each computer must allow it too: in SendCopy there, open Devices and turn on “Verification codes” for this phone."
    }
}
