package com.sendcopy.session

import com.sendcopy.domain.DeviceGroup
import com.sendcopy.domain.Meeting
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.domain.MeetingRole
import com.sendcopy.domain.MeetingStage
import com.sendcopy.domain.Peer
import com.sendcopy.domain.ShownCode
import com.sendcopy.domain.SixDigits
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.put

/** How a meeting ended. [peer] is null when the devices do not know each other now. */
internal class MeetingEnd(
    val purpose: MeetingPurpose?, val role: MeetingRole, val peer: Peer?,
    /** The one-time code that the other device used. Only the host of a transfer gets it. */
    val code: String?,
)

/** This phone meets another device: to join a group, to add a device, or to exchange one item with a code. */
class Meetings internal constructor(
    private val core: Core,
    private val clock: Clock,
    private val background: Background,
    private val whenOver: suspend (MeetingEnd) -> Unit,
) {
    private val active = MutableStateFlow<Meeting?>(null)
    private val waiting = MutableStateFlow(emptyList<String>())
    private val shown = MutableStateFlow<ShownCode?>(null)
    /** The user looks at the code of the group. */
    private var showsGroupCode = false
    private var isRenewing = false
    private var nextCheck = Instant.MIN
    /** The core shows one code at a time, so a new one would end the other. */
    internal var hasOneTimeCode: () -> Boolean = { false }
    /** The content of the last one-time code did not start yet. The core knows the device of only one code at a time. */
    internal var isCodeStarting: () -> Boolean = { false }
    internal val hasGroupCode get() = showsGroupCode
    /** Another device used a one-time code of this phone. */
    internal var whenCodeUsed: (String) -> Unit = {}

    /** What the user has to do now. Null when this phone meets nobody. */
    val current: StateFlow<Meeting?> = active.asStateFlow()
    /** Devices that entered the words of the group and wait for a member. Nothing is known about them yet. */
    val requests: StateFlow<List<String>> = waiting.asStateFlow()
    /** The code of the group, from [showGroupCode] until [hideGroupCode]. */
    val groupCode: StateFlow<ShownCode?> = shown.asStateFlow()

    /** Takes the words or the QR code of a group, or the digits or the QR code of one item. [current] tells what follows. */
    suspend fun enter(code: String) {
        // Six digits are always for one item. Of a QR code only the core knows what it is for, and it refuses it then.
        if (isCodeStarting() && !Meeting.isQrCode(code) && SixDigits.isComplete(code)) throw SessionException(OneTimeCodes.STARTING)
        call("enter_code") { put("code", code) }
    }

    /** The user says that the other device has accepted the number of this phone. */
    suspend fun confirmNumber() = call("confirm_number")
    suspend fun enterNumber(number: String) = call("enter_number") { put("number", number) }
    suspend fun cancel() = call("cancel_meeting", CoreLane.Local)

    /** Ends the meeting of a one-time code that the user gave up. Another one goes on. */
    internal suspend fun cancel(code: String) {
        if (active.value?.code == code) cancel()
    }

    suspend fun open(request: String) = call("open_request") { put("meetingId", request) }
    suspend fun decline(request: String) = call("decline_request") { put("meetingId", request) }

    /** Shows the code that lets another device join. It is renewed until [hideGroupCode]. */
    suspend fun showGroupCode() = background.complete {
        if (hasOneTimeCode()) throw SessionException("Cancel the current one-time code first.")
        showsGroupCode = true
        try {
            renewGroupCode()
        } catch (error: Exception) {
            showsGroupCode = false
            throw error
        }
    }

    fun hideGroupCode() {
        if (!showsGroupCode) return
        endGroupCode()
        background.launch { hideCode() }
    }

    /** The words change when a device leaves, and nobody can join a group that stands still. */
    internal fun follow(group: DeviceGroup?) {
        if (!showsGroupCode) return
        if (group?.isUsable != true) return hideGroupCode()
        val code = shown.value
        if (code != null && group.pairingCode != null && group.pairingCode != code.code) shown.value = code.copy(expires = clock.instant())
    }

    private fun endGroupCode() {
        showsGroupCode = false
        shown.value = null
    }

    internal suspend fun hideCode() {
        try {
            core.call(request("hide_code"), CoreLane.Local)
        } catch (_: CoreFailure) {
            // Without a connection there is no code.
        }
    }

    internal fun tick() {
        val now = clock.instant()
        // An event can get lost, and nothing else would take the meeting away.
        if (active.value != null && now >= nextCheck) background.launch { refreshCurrent() }
        // The code works for one device and for a short time.
        val code = shown.value
        if (code != null && now >= code.expires && active.value == null && !isRenewing) background.launch {
            try {
                renewGroupCode()
            } catch (error: Exception) {
                endGroupCode()
                throw error
            }
        }
    }

    internal suspend fun refresh() {
        refreshCurrent()
        refreshRequests()
    }

    internal suspend fun refreshRequests() {
        val list = read("join_requests") ?: return
        waiting.value = (list as? JsonArray).orEmpty().mapNotNull { it.text("meetingId") }
    }

    /** The event `meeting`. */
    internal suspend fun follow(data: JsonElement) {
        val purpose = purposeOf(data)
        when (data.text("stage")) {
            "done" -> {
                active.value = null
                if (purpose == MeetingPurpose.Join) hideGroupCode()
                val peer = data.text("deviceId")?.let { Peer(it, data.text("deviceName") ?: OTHER, data.text("platform").orEmpty(), isOnline = true) }
                whenOver(MeetingEnd(purpose, roleOf(data), peer, data.text("code")))
            }
            "failed" -> {
                active.value = null
                if (data.text("reason") != "cancelled") background.notify(data.text("message") ?: "The devices were not connected.")
                // The code is used up, also when nothing came of it.
                shown.value?.let { shown.value = it.copy(expires = clock.instant()) }
                whenOver(MeetingEnd(purpose, roleOf(data), null, data.text("code")))
            }
            else -> show(data)
        }
    }

    /** The connection is over, and every meeting and code with it. */
    internal fun end() {
        active.value = null
        waiting.value = emptyList()
        endGroupCode()
    }

    internal fun offline() {
        waiting.value = emptyList()
    }

    private suspend fun renewGroupCode() {
        isRenewing = true
        try {
            val code = core.call(request("show_group_code")).shownCode(clock)
            // The user has closed it meanwhile.
            if (showsGroupCode) shown.value = code else hideCode()
        } finally {
            isRenewing = false
        }
    }

    private suspend fun refreshCurrent() {
        nextCheck = clock.instant() + CHECK_PAUSE
        read("meeting")?.let(::show)
    }

    private fun show(data: JsonElement) {
        active.value = parse(data)?.after(active.value)
        active.value?.code?.let(whenCodeUsed)
    }

    /** Null without an answer. */
    private suspend fun read(op: String) = try {
        core.call(request(op), CoreLane.Local)
    } catch (_: CoreFailure) {
        null
    }

    private suspend fun call(op: String, lane: CoreLane = CoreLane.Command, fields: JsonObjectBuilder.() -> Unit = {}) = background.complete {
        try {
            core.call(request(op, fields), lane)
        } finally {
            refresh()
        }
        Unit
    }

    internal companion object {
        const val OTHER = "the other device"
        private val CHECK_PAUSE: Duration = Duration.ofSeconds(3)

        private fun purposeOf(data: JsonElement) = when (data.text("purpose")) {
            "join" -> MeetingPurpose.Join
            "transfer" -> MeetingPurpose.Transfer
            else -> null
        }

        private fun roleOf(data: JsonElement) = if (data.text("role") == "host") MeetingRole.Host else MeetingRole.Guest

        private fun parse(data: JsonElement): Meeting? {
            val stage = when (data.text("stage")) {
                "waiting" -> MeetingStage.Waiting
                "show-number" -> MeetingStage.ShowNumber
                "enter-number" -> MeetingStage.EnterNumber
                "confirm" -> MeetingStage.Confirm
                "finishing" -> MeetingStage.Finishing
                else -> return null
            }
            return Meeting(stage, purposeOf(data) ?: return null, roleOf(data), data.text("number"), data.text("deviceName"), data.text("code"))
        }
    }
}

/** The answer of the core to the commands that show a code. */
internal fun JsonElement.shownCode(clock: Clock): ShownCode {
    val code = text("code")
    val qr = text("qr")
    if (code == null || qr == null) throw SessionException("The relay sent no code.")
    return ShownCode(qr, code, clock.instant().plusSeconds(number("validitySeconds")?.toLong() ?: 60))
}
