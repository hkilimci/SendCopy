package com.sendcopy.presentation

import com.sendcopy.domain.IncomingOffer
import com.sendcopy.domain.OneTimeShare
import com.sendcopy.domain.PastTransfer
import com.sendcopy.domain.ReceivedFile
import com.sendcopy.domain.RelayAddress
import com.sendcopy.domain.TransferDirection
import com.sendcopy.domain.TransferJob
import com.sendcopy.domain.TransferResult
import com.sendcopy.domain.TransferRoute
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
    val isBundle: Boolean,
    /** Clipboard content and one-time codes always need their own answer. */
    val canReceiveAll: Boolean,
) {
    internal constructor(offer: IncomingOffer) : this(
        offer.transferId, if (offer.isBundle) "Incoming clipboard" else ReceivedFile.safeName(offer.fileName),
        "${offer.senderName} · ${Texts.size(offer.fileSize)}", offer.senderName, offer.isBundle, !offer.isBundle && offer.route != TransferRoute.OneTime,
    )
}

/** Text that waits for the user's answer. */
data class TextOfferUi(val title: String, val text: String)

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
    val textOffer: TextOfferUi? = null,
    val rows: List<TransferRow> = emptyList(),
    /** Files are copied before they can be sent. They are not in [rows] yet. */
    val isPreparing: Boolean = false,
    /** The newest one is the first. */
    val recent: List<PastRow> = emptyList(),
) {
    val incomingCount get() = offers.size + if (textOffer == null) 0 else 1
    val stoppedCount get() = rows.count { it.phase == TransferPhase.Stopped }
}

/** Our own one-time code. */
data class ShareUi(val code: String, val title: String, val countdown: String)

/** Offers, running and stopped transfers, and one-time codes. */
class TransfersModel internal constructor(
    private val session: RelaySession,
    private val activity: Activity,
    private val clock: Clock,
    scope: CoroutineScope,
    second: StateFlow<Instant>,
) {
    private val transfers = session.transfers
    private val code = MutableStateFlow("")

    val state: StateFlow<TransfersUi> =
        scope.derive(transfers.offers, session.textOffer, transfers.jobs, transfers.running, transfers.saving, transfers.progress, transfers.isPreparing, transfers.recent, session.settings) {
            TransfersUi(
                transfers.offers.value.map(::OfferRow),
                session.textOffer.value?.let { TextOfferUi("Text from ${it.senderName}", it.text) },
                transfers.jobs.value.map(::row),
                transfers.isPreparing.value,
                transfers.recent.value.map { PastRow(it) },
            )
        }

    val share: StateFlow<ShareUi?> = scope.derive(session.codes.share, second) {
        session.codes.share.value?.let {
            val left = Duration.between(clock.instant(), it.expires).toMillis().coerceAtLeast(0)
            ShareUi("${it.code.take(3)} ${it.code.drop(3)}", it.title, "Expires in ${(left + 999) / 1000} s")
        }
    }

    val codeInput: StateFlow<String> = code.asStateFlow()
    val canClaim: StateFlow<Boolean> = scope.derive(code, session.state, activity.current) {
        OneTimeShare.normalizeCode(code.value).length == OneTimeShare.CODE_LENGTH && session.state.value == ConnectionState.Online && activity.current.value == null
    }

    /** [all] also accepts the next files of this sender until none arrive for two minutes. */
    fun accept(id: String, all: Boolean = false) = answer(id) { activity.attempt { transfers.accept(it, all) } }
    fun decline(id: String) = answer(id) { activity.attempt("Transfer declined.") { transfers.reject(it) } }

    fun answerText(accept: Boolean) =
        activity.attempt(if (accept) "Text accepted." else "Text declined.") { session.answerText(accept) }

    fun cancel(id: String) = transfers.cancel(id)

    /** Without an ID it continues all stopped transfers. */
    fun retry(id: String? = null) {
        transfers.retry(id?.let(::setOf))
        if (session.state.value != ConnectionState.Online) activity.note("Transfers continue when SendCopy is connected.")
    }

    fun discard(id: String) = transfers.discard(setOf(id))

    fun discardStopped() {
        val ids = transfers.jobs.value.filter { it.problem != null }.map { it.id }.toSet()
        transfers.discard(ids)
        activity.note("${Texts.count(ids.size, "transfer")} discarded.")
    }

    fun clearRecent() = transfers.clearRecent()

    fun cancelShare() = session.codes.cancel()

    fun typeCode(text: String) {
        code.value = text
    }

    fun claim() {
        val input = code.value
        activity.run("Checking the code…") {
            session.codes.claim(input)
            code.value = ""
        }
    }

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
            isSending -> if (job.route == TransferRoute.Paired) "Waiting for the device" else "Waiting for approval"
            else -> "Starting"
        }
        return TransferRow(
            job.id, if (job.isBundle) job.title else ReceivedFile.safeName(job.name), "${if (isSending) "To" else "From"} ${job.peerName} · $state", isSending, phase, percent,
            if (job.isSaved) "The content is already saved on this phone. Only the confirmation to the sender is missing."
            else "It also ends on the other device. Parts that already arrived are deleted.",
        )
    }
}
