package com.sendcopy.presentation

import com.sendcopy.domain.Meeting
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.domain.MeetingRole
import com.sendcopy.domain.MeetingStage
import com.sendcopy.domain.SixDigits
import com.sendcopy.session.Meetings
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** What the user has to do while this phone and another device get to know each other. */
data class MeetingUi(
    val purpose: MeetingPurpose,
    val stage: MeetingStage,
    /** At [MeetingStage.ShowNumber] this is the number. */
    val title: String,
    val text: String?,
    val canCancel: Boolean,
) {
    internal constructor(meeting: Meeting) : this(meeting.purpose, meeting.stage, title(meeting), text(meeting), meeting.stage != MeetingStage.Finishing || meeting.role == MeetingRole.Host)

    private companion object {
        fun isRequest(meeting: Meeting) = meeting.purpose == MeetingPurpose.Join && meeting.role == MeetingRole.Guest

        fun title(meeting: Meeting) = when (meeting.stage) {
            MeetingStage.Waiting -> if (isRequest(meeting)) "Waiting for the other device…" else "Connecting to the other device…"
            MeetingStage.ShowNumber -> SixDigits.show(meeting.number.orEmpty())
            MeetingStage.EnterNumber -> "Type the number that ${meeting.deviceName ?: "the other device"} shows"
            MeetingStage.Confirm -> "Did the other device accept the number?"
            MeetingStage.Finishing -> if (meeting.isNumberAccepted) "The number is right. Confirm it on the other device now." else "Connecting the devices…"
        }

        fun text(meeting: Meeting) = when (meeting.stage) {
            MeetingStage.Waiting -> if (isRequest(meeting)) "Open the request in SendCopy on a device of the group." else null
            MeetingStage.ShowNumber -> "Type this number on the other device. It shows that nobody is in between."
            MeetingStage.EnterNumber -> "It is on the screen of the other device."
            MeetingStage.Confirm -> "Say yes only if you see it there."
            MeetingStage.Finishing -> null
        }
    }
}

/** The code of the group. */
data class GroupCodeUi(val qr: String, val words: String)

/** Meetings with other devices, and the code that adds a device to the group. */
class MeetingsModel internal constructor(session: RelaySession, private val activity: Activity, scope: CoroutineScope) {
    private val meetings: Meetings = session.meetings
    private val number = MutableStateFlow("")

    /** Null when this phone meets nobody. */
    val state: StateFlow<MeetingUi?> = scope.derive(meetings.current) { meetings.current.value?.let(::MeetingUi) }
    /** Devices that wait for a member of the group. Nothing is known about them, not even a name. */
    val requests: StateFlow<List<String>> = meetings.requests
    /** Null while the user does not look at it. */
    val groupCode: StateFlow<GroupCodeUi?> = scope.derive(meetings.groupCode) { meetings.groupCode.value?.let { GroupCodeUi(it.qr, it.code) } }
    val numberInput: StateFlow<String> = number.asStateFlow()
    val canEnterNumber: StateFlow<Boolean> = scope.derive(number, activity.current) { SixDigits.isComplete(number.value) && activity.current.value == null }

    fun typeNumber(text: String) {
        number.value = text
    }

    fun enterNumber() {
        if (!canEnterNumber.value) return
        val typed = SixDigits.read(number.value)
        // A wrong number ends the meeting, so nobody needs it again.
        number.value = ""
        activity.run("Checking the number…") { meetings.enterNumber(typed) }
    }

    /** The other device has accepted the number of this phone. */
    fun confirm() = activity.attempt { meetings.confirmNumber() }
    fun cancel() = activity.attempt { meetings.cancel() }

    fun open(request: String) = activity.run("Connecting to the other device…") { meetings.open(request) }
    fun decline(request: String) = activity.run("Declining…", "The request was declined.") { meetings.decline(request) }

    fun showGroupCode() = activity.run("Creating a code…") { meetings.showGroupCode() }
    fun hideGroupCode() = meetings.hideGroupCode()

    /** The user scanned the QR code of a group or of one item. The core knows which one it is. */
    fun scanned(text: String) {
        if (Meeting.isQrCode(text)) enter(text) else activity.note("This is not a QR code of SendCopy.")
    }

    internal fun enter(code: String, done: () -> Unit = {}) = activity.run("Connecting to the other device…") {
        meetings.enter(code)
        done()
    }
}
