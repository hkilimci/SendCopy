package com.sendcopy.domain

import java.time.Duration
import java.time.Instant
import java.util.UUID
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder

enum class TransferDirection { Send, Receive }

/** Another device that this phone can send to. */
data class Peer(val id: String, val name: String, val platform: String, val isOnline: Boolean) {
    /** Only a computer can put a verification code on its clipboard. */
    val isComputer get() = platform.lowercase() in setOf("macos", "windows")
}

/** A failed core command. Decisions use [code] and [reason]; [message] is for people. */
data class CoreError(val code: String, val message: String, val reason: String? = null) {
    /** The relay did not answer, so the same command works later. */
    val isConnectionTrouble get() = code in setOf("transport", "disconnected", "timeout", "retry_later", "busy")
}

/** A file or clipboard content from another device. */
data class IncomingOffer(
    val transferId: String,
    val fileName: String,
    val fileSize: Long,
    val senderId: String,
    val senderName: String,
    val isClipboard: Boolean = false,
    /** False for devices of the group, for known devices that may always send, and after a one-time code. */
    val needsApproval: Boolean = true,
)

/**
 * One transfer that is running, waiting, or stopped with a problem. The host saves it before it
 * starts, because its ID is what lets both devices continue after an interruption.
 */
@Serializable
data class TransferJob(
    val id: String,
    val server: String,
    val direction: TransferDirection,
    /**
     * The file in a private folder of this transfer. A file to send was copied there from the app
     * that shared it. A received file is copied from there to the Downloads folder when it is complete.
     * It stays until the sender knows, because the core looks for it when it repeats the confirmation.
     */
    val path: String,
    val name: String,
    /** The file holds the formats of a clipboard item. The name never tells that, because the other device chose it. */
    val isClipboard: Boolean,
    val peerId: String,
    val peerName: String,
    /** When the user started or last retried it. */
    @Serializable(InstantSerializer::class) val started: Instant,
    /** It goes to the device that used a one-time code, which counts for one transfer. */
    val isOneTime: Boolean = false,
    /** Bytes of a received file. */
    val size: Long = 0,
    /** The received file in the Downloads folder. */
    val stored: StoredFile? = null,
    /** The content reached its place on this phone. Only the confirmation to the sender is missing. */
    val isSaved: Boolean = false,
    /** Why the transfer stopped. It then waits for Retry or Discard. */
    val problem: String? = null,
) {
    val title get() = if (isClipboard) "Clipboard" else name

    fun stopped(problem: String) = copy(problem = problem)
    fun retried(now: Instant) = copy(problem = null, started = now)

    /**
     * The transfer after the app starts again. Android can end the app at any time, so a recent
     * transfer continues by itself. An old one asks first, because the user may no longer expect it.
     */
    fun restored(now: Instant) =
        if (problem == null && now >= started + RESUME_WINDOW) stopped("Interrupted when SendCopy was closed.") else this

    /**
     * Decides what happens to this transfer after an error, so that one failure never blocks the others.
     * @param isRestored the app has just started again. The core may not know the offer yet, because its sender has to send it again.
     */
    fun after(error: CoreError, isRestored: Boolean = false): TransferOutcome = when {
        error.isConnectionTrouble -> TransferOutcome.Wait
        isRestored && direction == TransferDirection.Receive && !isSaved && error.reason == "unavailable" -> TransferOutcome.Wait
        error.code == "delivery_unknown" -> TransferOutcome.Hold(stopped("No answer from $peerName. Retry continues where it stopped."))
        // Nothing is left to do here. For example, the relay no longer knows the transfer.
        isSaved -> TransferOutcome.Drop(unconfirmed())
        error.reason == "cancelled" -> TransferOutcome.Drop(TransferEnd(TransferResult.Cancelled, "$title: transfer cancelled."))
        // A code counts for one transfer, so this one cannot start again.
        isOneTime && (isClosed(error) || error.reason in strangers) -> failed("${error.message} $NEW_CODE")
        isClosed(error) -> when (direction) {
            // Sending again needs a new ID.
            TransferDirection.Send -> TransferOutcome.Hold(stopped(error.message).copy(id = newId()))
            TransferDirection.Receive -> failed(error.message)
        }
        // This includes "destination_exists": every transfer has a folder of its own, so a new name would not help.
        else -> TransferOutcome.Hold(stopped(error.message))
    }

    /** The content is safe, but the sender could not be told. [name] is the name that the content got here. */
    fun unconfirmed(name: String = title) = "$peerName may not know that it arrived.".let { TransferEnd(TransferResult.Done, "$name saved. $it", it) }

    /** The user gave the transfer up while it did not run. */
    fun discarded() = when {
        isSaved -> unconfirmed()
        problem == null -> TransferEnd(TransferResult.Cancelled)
        // The advice to retry is of no use any more.
        else -> TransferEnd(TransferResult.Failed, note = problem.substringBefore(" Retry "))
    }

    /** The ID is over for both devices. The relay also takes only one version of a file under it. */
    private fun isClosed(error: CoreError) =
        error.reason in closedForGood || (direction == TransferDirection.Send && (error.code == "integrity" || error.reason == "conflict"))

    private fun failed(note: String) = TransferOutcome.Drop(TransferEnd(TransferResult.Failed, "$title: $note", note))

    companion object {
        /** Name of the file with the formats of a clipboard item. */
        const val BUNDLE_NAME = "sendcopy-clipboard.scclip"

        private val RESUME_WINDOW: Duration = Duration.ofHours(1)
        private const val NEW_CODE = "Create a new code to send it again."
        private val closedForGood = setOf("declined", "peer_cancelled", "not_accepted", "expired", "unavailable", "removed")
        /** The devices do not know each other any more. */
        private val strangers = setOf("unknown_device", "not_authorized")

        fun newId() = UUID.randomUUID().toString()

        fun send(path: String, name: String, isClipboard: Boolean, peer: Peer, server: String, now: Instant) = TransferJob(
            id = newId(), server = server, direction = TransferDirection.Send, path = path, name = name, isClipboard = isClipboard,
            peerId = peer.id, peerName = peer.name, started = now,
        )

        fun receive(offer: IncomingOffer, server: String, path: String, now: Instant) = TransferJob(
            id = offer.transferId, server = server, direction = TransferDirection.Receive, path = path, name = offer.fileName, isClipboard = offer.isClipboard,
            peerId = offer.senderId, peerName = offer.senderName, started = now, size = offer.fileSize,
        )
    }
}

sealed interface TransferOutcome {
    /** Connection trouble: continues without the user. */
    data object Wait : TransferOutcome
    /** Stays in the list until the user decides. */
    data class Hold(val job: TransferJob) : TransferOutcome
    /** Over. Only its end is left. */
    data class Drop(val end: TransferEnd) : TransferOutcome
}

@Serializable
enum class TransferResult { Done, Cancelled, Failed }

/** How a transfer ended. [message] tells the user at that moment. [note] is for the recent transfers, which already show the title. */
data class TransferEnd(val result: TransferResult, val message: String? = null, val note: String? = null)

/** A transfer that is over. The list of recent transfers shows what happened to it. */
@Serializable
data class PastTransfer(
    val id: String,
    val direction: TransferDirection,
    val title: String,
    val peerName: String,
    @Serializable(InstantSerializer::class) val ended: Instant,
    val result: TransferResult,
    val note: String? = null,
) {
    constructor(job: TransferJob, end: TransferEnd, ended: Instant) : this(job.id, job.direction, job.title, job.peerName, ended, end.result, end.note)

    companion object {
        const val LIMIT = 50
    }
}

/** The newest transfer is the first one. */
fun List<PastTransfer>.adding(new: List<PastTransfer>) = (new + this).distinctBy { it.id }.take(PastTransfer.LIMIT)

/**
 * Transfers that may start now. Receiving never waits. Files to one device go one after another,
 * but a device that has not answered yet does not hold up the others.
 */
fun List<TransferJob>.startable(running: Set<String>, server: String): List<TransferJob> {
    val occupied = filter { it.direction == TransferDirection.Send && it.id in running }.map { it.peerId }.toMutableSet()
    return filter {
        it.problem == null && it.server == server && it.id !in running &&
            (it.direction == TransferDirection.Receive || occupied.add(it.peerId))
    }
}

internal object InstantSerializer : KSerializer<Instant> {
    override val descriptor = PrimitiveSerialDescriptor("java.time.Instant", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: Instant) = encoder.encodeString(value.toString())
    override fun deserialize(decoder: Decoder): Instant = Instant.parse(decoder.decodeString())
}
