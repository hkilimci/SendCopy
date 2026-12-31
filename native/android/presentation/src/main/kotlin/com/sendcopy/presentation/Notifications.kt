package com.sendcopy.presentation

import com.sendcopy.domain.BackgroundWork
import com.sendcopy.domain.MeetingStage
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

enum class AlertAction { Accept, AcceptAll, Decline }

/** A notification for a user who does not see the app. The ID stays the same while its content changes. */
data class Alert(
    val id: String, val title: String, val text: String, val actions: List<AlertAction> = emptyList(),
    /** Opens with a tap. */
    val section: Section = Section.Transfers,
    /** Nobody waits for an answer. */
    val isNews: Boolean = false,
)

/** The notification that Android requires while the foreground service runs. */
data class ServiceStatus(
    val title: String,
    val text: String,
    val percent: Int? = null,
    /** The phone must not sleep now. */
    val isTransferring: Boolean = false,
)

/** What the notifications of the phone show. */
class Notifications internal constructor(
    private val session: RelaySession,
    private val transfers: TransfersModel,
    private val devices: DevicesModel,
    private val meetings: MeetingsModel,
    scope: CoroutineScope,
    private val isVisible: StateFlow<Boolean>,
) {
    /** The last thing that happened while the app was not visible. */
    private val news = MutableStateFlow<String?>(null)
    /** Android did not let the service run for a verification code. The code can arrive nevertheless. */
    private var isCodeRefused = false

    /** Empty while the user sees the app, because the app shows the same. */
    val alerts: StateFlow<List<Alert>> = scope.derive(isVisible, transfers.state, meetings.requests, meetings.state, devices.newcomers, news) {
        if (isVisible.value) emptyList() else buildList {
            for (offer in transfers.state.value.offers) add(alert(offer))
            // The text itself can be private, and a notification can be on the lock screen.
            for (offer in session.textOffers.value) add(Alert(TEXT + offer.id, "Incoming text", "${offer.senderName} wants to send text.", listOf(AlertAction.Accept, AlertAction.Decline)))
            // The next step needs the screen, because two people or two screens have to agree.
            for (request in meetings.requests.value) add(Alert(JOIN + request, "Join request", "A new device wants to join your group. Open this only if you are adding a device now.", section = Section.Devices))
            meetings.state.value?.takeIf { it.stage in userStages }?.let { add(Alert(MEETING, "Your other device is ready", "Open SendCopy to connect the devices.", section = AppModel.sectionOf(it.purpose))) }
            for (device in devices.newcomers.value) add(Alert(JOINED + device.id, "New device", device.text, section = Section.Devices, isNews = true))
            news.value?.let { add(Alert(NEWS, "SendCopy", it, isNews = true)) }
        }
    }

    /** Null when the service must not run. */
    val service: StateFlow<ServiceStatus?> = scope.derive(session.need, transfers.state, session.transfers.isPreparing, session.state, meetings.state) {
        if (session.need.value.isServiceNeeded) status(session.need.value.work) else null
    }

    /** The user tapped a button of an alert. */
    fun perform(alertId: String, action: AlertAction) {
        if (alertId.startsWith(TEXT)) return transfers.answerText(alertId.removePrefix(TEXT), action != AlertAction.Decline)
        val offer = alertId.removePrefix(OFFER)
        if (action == AlertAction.Decline) transfers.decline(offer) else transfers.accept(offer, all = action == AlertAction.AcceptAll)
    }

    /** The user removed the notification. */
    fun dismiss(alertId: String) {
        if (alertId == NEWS) news.value = null
    }

    /** Android ended the app and refused to run its service again. Without a message nobody would notice. */
    fun reportRefusedService() {
        val work = session.need.value.work
        if (BackgroundWork.AutoSend in work) isCodeRefused = true
        if (isVisible.value) return
        if (BackgroundWork.StayReachable in work) tell("Android stopped SendCopy in the background. Open it, so that your devices can send to this phone again.")
        else if (BackgroundWork.Transfer in work) tell("Android stopped SendCopy during a transfer. Open it to continue.")
    }

    /** Only the refusal is told. A computer that is switched off is no problem of the phone. */
    internal fun reportCode(hasArrived: Boolean) {
        if (!hasArrived && isCodeRefused) tell("A verification code did not reach your computer, because Android does not let SendCopy work in the background. Allow it in the battery settings of SendCopy.")
        isCodeRefused = false
    }

    internal fun tell(text: String) {
        news.value = text
    }

    internal fun clearNews() {
        news.value = null
    }

    private fun alert(offer: OfferRow) = Alert(
        OFFER + offer.id, if (offer.isClipboard) "Incoming clipboard" else "Incoming file",
        if (offer.isClipboard) "${offer.sender} wants to send clipboard content." else "${offer.sender} wants to send ${offer.title}.",
        listOfNotNull(AlertAction.Accept, AlertAction.AcceptAll.takeIf { !offer.isClipboard }, AlertAction.Decline),
    )

    private fun status(work: Set<BackgroundWork>): ServiceStatus {
        val open = transfers.state.value.rows.filter { it.phase != TransferPhase.Stopped }
        val current = open.find { it.phase != TransferPhase.Waiting } ?: open.firstOrNull()
        return when {
            BackgroundWork.Transfer in work && current != null ->
                if (open.size > 1) ServiceStatus("${open.size} transfers", current.title, current.percent, isTransferring = true)
                else ServiceStatus(if (current.isSending) "Sending ${current.title}" else "Receiving ${current.title}", current.detail, current.percent, isTransferring = true)
            session.transfers.isPreparing.value -> ServiceStatus("Preparing files", "They are sent when they are ready.", isTransferring = true)
            BackgroundWork.AutoSend in work -> ServiceStatus("Sending a verification code", "It goes to your computer.", isTransferring = true)
            session.state.value != ConnectionState.Online -> ServiceStatus("SendCopy is offline", "It connects again by itself.")
            BackgroundWork.Offer in work -> ServiceStatus("A device wants to send something", "Open SendCopy to answer.")
            BackgroundWork.Joining in work -> ServiceStatus("Connecting your devices", meetings.state.value?.takeIf { it.stage == MeetingStage.Waiting }?.text ?: "Open SendCopy to continue.")
            BackgroundWork.OneTimeCode in work -> ServiceStatus("One-time code", "Waiting for the other device.")
            else -> ServiceStatus("Ready to receive", "Your other devices can send to this phone.")
        }
    }

    private companion object {
        const val OFFER = "offer:"
        const val JOIN = "join:"
        const val JOINED = "joined:"
        const val TEXT = "text:"
        const val MEETING = "meeting"
        const val NEWS = "news"

        /** The user has to do something at these. */
        val userStages = setOf(MeetingStage.ShowNumber, MeetingStage.EnterNumber, MeetingStage.Confirm)
    }
}
