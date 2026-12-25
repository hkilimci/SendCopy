package com.sendcopy.presentation

import com.sendcopy.domain.BackgroundWork
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

enum class AlertAction { Accept, AcceptAll, Decline }

/** A notification for a user who does not see the app. The ID stays the same while its content changes. */
data class Alert(val id: String, val title: String, val text: String, val actions: List<AlertAction> = emptyList())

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
    scope: CoroutineScope,
    private val isVisible: StateFlow<Boolean>,
) {
    /** The last thing that happened while the app was not visible. */
    private val news = MutableStateFlow<String?>(null)

    /** Empty while the user sees the app, because the app shows the same. */
    val alerts: StateFlow<List<Alert>> = scope.derive(isVisible, transfers.state, devices.requests, news) {
        if (isVisible.value) emptyList() else buildList {
            for (offer in transfers.state.value.offers) add(alert(offer))
            // The text itself can be private, and a notification can be on the lock screen.
            session.textOffer.value?.let { add(Alert(TEXT, "Incoming text", "${it.senderName} wants to send text.", listOf(AlertAction.Accept, AlertAction.Decline))) }
            for (request in devices.requests.value) add(Alert(JOIN + request.id, "Join request", "${request.name} wants to join your group.", listOf(AlertAction.Accept, AlertAction.Decline)))
            news.value?.let { add(Alert(NEWS, "SendCopy", it)) }
        }
    }

    /** Null when the service must not run. */
    val service: StateFlow<ServiceStatus?> = scope.derive(session.need, transfers.state, session.transfers.isPreparing, session.state) {
        if (session.need.value.isServiceNeeded) status(session.need.value.work) else null
    }

    /** The user tapped a button of an alert. */
    fun perform(alertId: String, action: AlertAction) {
        if (alertId == TEXT) return transfers.answerText(action != AlertAction.Decline)
        if (alertId.startsWith(JOIN)) return devices.answer(alertId.removePrefix(JOIN), action != AlertAction.Decline)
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
        if (isVisible.value) return
        if (BackgroundWork.StayReachable in work) tell("Android stopped SendCopy in the background. Open it, so that your devices can send to this phone again.")
        else if (BackgroundWork.Transfer in work) tell("Android stopped SendCopy during a transfer. Open it to continue.")
    }

    internal fun tell(text: String) {
        news.value = text
    }

    internal fun clearNews() {
        news.value = null
    }

    private fun alert(offer: OfferRow) = Alert(
        OFFER + offer.id, if (offer.isBundle) "Incoming clipboard" else "Incoming file",
        if (offer.isBundle) "${offer.sender} wants to send clipboard content." else "${offer.sender} wants to send ${offer.title}.",
        listOfNotNull(AlertAction.Accept, AlertAction.AcceptAll.takeIf { offer.canReceiveAll }, AlertAction.Decline),
    )

    private fun status(work: Set<BackgroundWork>): ServiceStatus {
        val open = transfers.state.value.rows.filter { it.phase != TransferPhase.Stopped }
        val current = open.find { it.phase != TransferPhase.Waiting } ?: open.firstOrNull()
        return when {
            BackgroundWork.Transfer in work && current != null ->
                if (open.size > 1) ServiceStatus("${open.size} transfers", current.title, current.percent, isTransferring = true)
                else ServiceStatus(if (current.isSending) "Sending ${current.title}" else "Receiving ${current.title}", current.detail, current.percent, isTransferring = true)
            session.transfers.isPreparing.value -> ServiceStatus("Preparing files", "They are sent when they are ready.", isTransferring = true)
            session.state.value != ConnectionState.Online -> ServiceStatus("SendCopy is offline", "It connects again by itself.")
            BackgroundWork.Offer in work -> ServiceStatus("A device wants to send something", "Open SendCopy to answer.")
            BackgroundWork.Joining in work -> ServiceStatus("Waiting to join a group", "Accept this phone on a device of the group.")
            BackgroundWork.OneTimeCode in work -> ServiceStatus("One-time code", "Waiting for the other device.")
            else -> ServiceStatus("Ready to receive", "Your other devices can send to this phone.")
        }
    }

    private companion object {
        const val OFFER = "offer:"
        const val JOIN = "join:"
        const val TEXT = "text"
        const val NEWS = "news"
    }
}
