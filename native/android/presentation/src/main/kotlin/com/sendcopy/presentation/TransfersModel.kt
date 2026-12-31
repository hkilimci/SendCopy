package com.sendcopy.presentation

import com.sendcopy.domain.IncomingOffer
import com.sendcopy.domain.PastTransfer
import com.sendcopy.domain.ReceivedFile
import com.sendcopy.domain.RelayAddress
import com.sendcopy.domain.SixDigits
import com.sendcopy.domain.TransferDirection
import com.sendcopy.domain.TransferJob
import com.sendcopy.domain.TransferResult
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.RelaySession
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** A file or clipboard content that waits for the user's answer. */
data class OfferRow(
    val id: String,
    val title: String,
    val detail: String,
    val sender: String,
    /** It always needs its own answer. A file can come with others that need none. */
    val isClipboard: Boolean,
) {
    internal constructor(offer: IncomingOffer) : this(
        offer.transferId, if (offer.isClipboard) "Incoming clipboard" else ReceivedFile.safeName(offer.fileName),
        "${offer.senderName} · ${Texts.size(offer.fileSize)}", offer.senderName, offer.isClipboard,
    )
}

/** Text that waits for the user's answer. */
data class TextOfferUi(val id: String, val title: String, val text: String)

enum class TransferPhase {
    Waiting, Running,
    /** Everything has arrived. The user can no longer cancel. */
    Saving,
    Stopped,
}

/** One transfer in the list. */
data class TransferRow(
    val id: String,
    val title: String,
    val detail: String,
    val isSending: Boolean,
    val phase: TransferPhase,
    /** Null until the first part has arrived. */
    val percent: Int?,
    /** What discarding means for this transfer. */
    val discardText: String,
)

/** A transfer that is over. The screen writes the time as the phone does. */
data class PastRow(
    val id: String,
    val title: String,
    /** For example "To Mac". */
    val device: String,
    val ended: Instant,
    val result: String,
    val note: String?,
    val isSending: Boolean,
    val hasFailed: Boolean,
) {
    internal constructor(transfer: PastTransfer, isSending: Boolean = transfer.direction == TransferDirection.Send) : this(
        transfer.id, transfer.title, "${if (isSending) "To" else "From"} ${transfer.peerName}", transfer.ended,
        when (transfer.result) {
            TransferResult.Done -> if (isSending) "Sent" else "Received"
            TransferResult.Cancelled -> "Cancelled"
            TransferResult.Failed -> "Failed"
        },
        transfer.note, isSending, transfer.result == TransferResult.Failed,
    )
}

data class TransfersUi(
    val offers: List<OfferRow> = emptyList(),
    val textOffers: List<TextOfferUi> = emptyList(),
    val rows: List<TransferRow> = emptyList(),
    /** Files are copied before they can be sent. They are not in [rows] yet. */
    val isPreparing: Boolean = false,
    /** The newest one is the first. */
    val recent: List<PastRow> = emptyList(),
) {
    val incomingCount get() = offers.size + textOffers.size
    val stoppedIds get() = rows.filter { it.phase == TransferPhase.Stopped }.map { it.id }.toSet()
}

/** Our own one-time code. */
data class ShareUi(val code: String, val qr: String, val title: String, val countdown: String)

/** Offers, running and stopped transfers, and one-time codes. */
class TransfersModel internal constructor(
    private val session: RelaySession,
    private val activity: Activity,
    private val meetings: MeetingsModel,
    private val clock: Clock,
    scope: CoroutineScope,
    second: StateFlow<Instant>,
) {
    private val transfers = session.transfers
    private val code = MutableStateFlow("")

    val state: StateFlow<TransfersUi> =
        scope.derive(transfers.offers, session.textOffers, transfers.jobs, transfers.running, transfers.saving, transfers.progress, transfers.isPreparing, transfers.recent, session.settings) {
            TransfersUi(
                transfers.offers.value.map(::OfferRow),
                session.textOffers.value.map { TextOfferUi(it.id, "Text from ${it.senderName}", it.text) },
                transfers.jobs.value.map(::row),
                transfers.isPreparing.value,
                transfers.recent.value.map { PastRow(it) },
            )
        }

    val share: StateFlow<ShareUi?> = scope.derive(session.codes.share, second) {
        session.codes.share.value?.let {
            val left = Duration.between(clock.instant(), it.code.expires).toMillis().coerceAtLeast(0)
            ShareUi(SixDigits.show(it.code.code), it.code.qr, it.title, "Expires in ${(left + 999) / 1000} s")
        }
    }

    val codeInput: StateFlow<String> = code.asStateFlow()
    val canClaim: StateFlow<Boolean> = scope.derive(code, session.state, activity.current, transfers.jobs, transfers.progress) {
        SixDigits.isComplete(code.value) && session.state.value == ConnectionState.Online && activity.current.value == null && !transfers.isStartingByCode
    }

    /** [all] also accepts the next files of this sender until none arrive for two minutes. */
    fun accept(id: String, all: Boolean = false) = answer(id) { activity.attempt { transfers.accept(it, all) } }
    fun decline(id: String) = answer(id) { activity.attempt("Transfer declined.") { transfers.reject(it) } }

    fun answerText(id: String, accept: Boolean) {
        val offer = session.textOffers.value.find { it.id == id } ?: return activity.note("This text does not wait any more.")
        activity.attempt(if (accept) "Text accepted." else "Text declined.") { session.answerText(offer, accept) }
    }

    fun cancel(id: String) = transfers.cancel(id)

    /** Without an ID it continues all stopped transfers. */
    fun retry(id: String? = null) {
        transfers.retry(id?.let(::setOf))
        if (session.state.value != ConnectionState.Online) activity.note("Transfers continue when SendCopy is connected.")
    }

    fun discard(id: String) = transfers.discard(setOf(id))

    /** [ids] are the transfers that the user was asked about. Another one can have stopped since, and one of them can run again. */
    fun discardStopped(ids: Set<String>) {
        val stopped = transfers.jobs.value.filter { it.problem != null && it.id in ids }.map { it.id }.toSet()
        transfers.discard(stopped)
        activity.note("${Texts.count(stopped.size, "transfer")} discarded.")
    }

    fun clearRecent() = transfers.clearRecent()

    fun cancelShare() = session.codes.cancel()

    fun typeCode(text: String) {
        code.value = text
    }

    /** Enters a code from another device. The content arrives without a further question. */
    fun claim() = meetings.enter(SixDigits.read(code.value)) { code.value = "" }

    private fun answer(id: String, action: (IncomingOffer) -> Unit) {
        val offer = transfers.offers.value.find { it.transferId == id }
        // A notification can show an offer that is already over.
        if (offer == null) activity.note("This offer is no longer available.") else action(offer)
    }

    private fun row(job: TransferJob): TransferRow {
        val isSending = job.direction == TransferDirection.Send
        val phase = when {
            job.id in transfers.saving.value -> TransferPhase.Saving
            job.id in transfers.running.value -> TransferPhase.Running
            job.problem != null -> TransferPhase.Stopped
            else -> TransferPhase.Waiting
        }
        val progress = transfers.progress.value[job.id]?.takeIf { phase == TransferPhase.Running }
        val percent = progress?.takeIf { it.waitingFor == null }?.let { (it.share * 100).toInt() }?.takeIf { it > 0 }
        val state = when {
            phase == TransferPhase.Stopped -> job.problem
            job.server != session.settings.value.server -> "Waiting for ${if (job.server == RelayAddress.SENDCOPY) "SendCopy" else job.server}"
            phase == TransferPhase.Waiting -> "Waiting"
            phase == TransferPhase.Saving -> "Saving"
            progress?.waitingFor != null -> progress.waitingFor
            percent != null -> "$percent%"
            isSending -> if (session.isMember(job.peerId) || job.isOneTime) "Waiting for the device" else "Waiting for approval"
            else -> "Starting"
        }
        return TransferRow(
            job.id, if (job.isClipboard) job.title else ReceivedFile.safeName(job.name), "${if (isSending) "To" else "From"} ${job.peerName} · $state", isSending, phase, percent,
            if (job.isSaved) "The content is already saved on this phone. Only the confirmation to the sender is missing."
            else "It also ends on the other device. Parts that already arrived are deleted.",
        )
    }
}
