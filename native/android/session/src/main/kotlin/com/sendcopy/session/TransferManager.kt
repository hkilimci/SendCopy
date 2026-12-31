package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.CoreError
import com.sendcopy.domain.IncomingOffer
import com.sendcopy.domain.Outgoing
import com.sendcopy.domain.PastTransfer
import com.sendcopy.domain.Peer
import com.sendcopy.domain.ReceiveConsent
import com.sendcopy.domain.ReceivedFile
import com.sendcopy.domain.TransferDirection
import com.sendcopy.domain.TransferEnd
import com.sendcopy.domain.TransferJob
import com.sendcopy.domain.TransferOutcome
import com.sendcopy.domain.TransferResult
import com.sendcopy.domain.adding
import com.sendcopy.domain.startable
import java.io.File
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.util.UUID
import java.util.concurrent.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.put

/** A transfer that ended here while the relay did not answer. The other device still waits for it. */
@Serializable
internal data class ClosedTransfer(val id: String, val server: String)

/**
 * Sends and receives files and clipboard content. All transfers are in one saved list. They run in
 * parallel, and a transfer that stopped does not block the others.
 */
class TransferManager internal constructor(
    private val core: Core,
    private val vault: Vault,
    private val history: HistoryLibrary,
    private val files: PhoneFiles,
    private val clock: Clock,
    private val io: CoroutineDispatcher,
    private val background: Background,
    private val received: ReceivedClips,
    saved: List<TransferJob>,
    savedRecent: List<PastTransfer>,
    savedClosing: List<ClosedTransfer>,
) {
    /** The app ended before it had saved that the user gave these up. */
    private val givenUp = saved.filter { job -> savedClosing.any { it.id == job.id } }
    /**
     * Clipboard content that the user gave up, but that can have arrived. It stays in the list until it is in the history,
     * because the next start deletes every file that the list does not have.
     */
    private val leaving = givenUp.filter { it.isUnsavedClipboard }.map { it.id }.toMutableSet()
    private val jobList = MutableStateFlow(saved.filter { it !in givenUp || it.id in leaving }.map { it.restored(clock.instant()) })
    private val runningIds = MutableStateFlow(emptySet<String>())
    private val savingIds = MutableStateFlow(emptySet<String>())
    private val shares = MutableStateFlow(emptyMap<String, RunProgress>())
    private val offerList = MutableStateFlow(emptyList<IncomingOffer>())
    private val recentList = MutableStateFlow(savedRecent)
    private val writer = StateWriter(jobList, io, isSaved = givenUp.isEmpty()) { vault.saveJson(STORE, it) }
    private val recentWriter = StateWriter(recentList, io) { vault.saveJson(RECENT, it) }
    private val closing = MutableStateFlow(savedClosing)
    private val closingWriter = StateWriter(closing, io) { vault.saveJson(CLOSING, it) }

    /** Nothing may reach the relay under an ID that is not on disk. */
    private val unsaved = mutableSetOf<String>()
    /** Offers whose jobs are not in the list yet. */
    private val accepting = mutableSetOf<String>()
    /** Running transfers that the user cancelled before the core had started them. */
    private val cancelled = mutableSetOf<String>()
    private var server: String? = null
    private var resumeAt = Instant.MIN
    /** The core knows the offers only after it has read them, and it cannot receive a file before. */
    private var hasOffers = false
    private var nextOffers = Instant.MIN
    /** Received transfers of the last start, and how long their offers can take. */
    private var restored = jobList.value.filter { it.direction == TransferDirection.Receive }.map { it.id }.toSet()
    private var restoredEnd: Instant? = null
    private var refreshing = false
    private var refreshAgain = false
    /** The device whose one-time code the user entered, and how long its content is expected. */
    private var expected: Pair<String, Instant>? = null

    internal val consent = ReceiveConsent()
    internal val outbox = Outbox(core, vault, files, io)

    val jobs: StateFlow<List<TransferJob>> = jobList.asStateFlow()
    /** Transfers that are over, the newest first. */
    val recent: StateFlow<List<PastTransfer>> = recentList.asStateFlow()
    val running: StateFlow<Set<String>> = runningIds.asStateFlow()
    /** Running transfers that have arrived and are now copied to the shared storage. They can no longer be cancelled. */
    val saving: StateFlow<Set<String>> = savingIds.asStateFlow()
    /** Finished share of each running transfer, from 0 to 1. */
    val progress: StateFlow<Map<String, RunProgress>> = shares.asStateFlow()
    /** Offers that wait for an answer. */
    val offers: StateFlow<List<IncomingOffer>> = offerList.asStateFlow()
    /** True while files are copied before they can be sent. */
    val isPreparing: StateFlow<Boolean> = outbox.isPreparing.asStateFlow()

    init {
        for (job in jobList.value) if (job.id in leaving) leave(job)
        val others = givenUp.filter { it.id !in leaving }
        if (others.isNotEmpty()) background.launch(SAVE_PROBLEM) { cleanUp(others) }
    }

    /** Sends all items, or none of them when one cannot be sent. */
    suspend fun send(items: List<Outgoing>, peer: Peer) = background.complete {
        val server = requireServer()
        val prepared = outbox.prepare(items)
        try {
            enqueue(prepared.map { TransferJob.send(it.path, it.name, it.isClipboard, peer, server, clock.instant()) })
        } catch (error: Exception) {
            for (item in prepared) removeWorkFolder(item.path)
            throw error
        }
    }

    /** [all] also accepts further files of this sender while they keep arriving. */
    suspend fun accept(offer: IncomingOffer, all: Boolean = false) = background.complete {
        // The user can tap twice, or answer an offer that was withdrawn meanwhile.
        if (offerList.value.any { it.transferId == offer.transferId }) take(offer, all)
    }

    suspend fun reject(offer: IncomingOffer) = background.complete {
        dropOffer(offer)
        try {
            core.call(request("reject_transfer") { put("transferId", offer.transferId) })
        } catch (error: Exception) {
            background.launch { refreshOffers() }
            throw error
        }
    }

    /** Stops a running transfer. A waiting one is discarded. */
    fun cancel(id: String) {
        if (id !in runningIds.value) discard(setOf(id)) else if (!core.cancel(id)) cancelled += id
    }

    /** Continues stopped transfers. Without IDs it continues all of them. */
    fun retry(ids: Set<String>? = null) {
        val chosen = jobList.value.filter { it.problem != null && (ids == null || it.id in ids) }.map { it.id }.toSet()
        unsaved += chosen
        jobList.update { jobs -> jobs.map { if (it.id in chosen) it.retried(clock.instant()) else it } }
        resumeAt = Instant.MIN
        background.launch {
            try {
                writer.save()
            } catch (error: Exception) {
                jobList.update { jobs -> jobs.map { if (it.id in chosen) it.stopped("The transfer list could not be saved.") else it } }
                throw error
            } finally {
                unsaved -= chosen
            }
            pump()
        }
    }

    /** Ends transfers for both devices and deletes what they left behind. Running ones are not touched. */
    fun discard(ids: Set<String>) {
        val (clipboards, others) = jobList.value.filter { it.id in ids && it.id !in runningIds.value && it.id !in leaving }.partition { it.isUnsavedClipboard }
        drop(others)
        for (job in clipboards) {
            leaving += job.id
            leave(job)
        }
    }

    /** Stores the content if it is here, and then forgets the transfer. */
    private fun leave(job: TransferJob) = background.launch {
        try {
            if (holdsOnlyCopy(job)) rescue(job)
        } finally {
            leaving -= job.id
            drop(listOf(job))
        }
    }

    private fun drop(gone: List<TransferJob>) {
        val ids = gone.map { it.id }.toSet()
        jobList.update { jobs -> jobs.filter { it.id !in ids } }
        remember(gone.map { it to it.discarded() })
        for (job in gone) {
            consent.ended(job.id, clock.instant())
            // A saved transfer is complete, so there is nothing to end.
            if (!job.isSaved) close(job)
        }
        background.launch(SAVE_PROBLEM) { cleanUp(gone) }
    }

    /** Deletes what discarded transfers left behind. */
    private suspend fun cleanUp(gone: List<TransferJob>) {
        writer.save()
        for (job in gone) removeWorkFolder(job.path)
    }

    /** The content of an entered code arrives in a moment. */
    internal fun expect(senderId: String) {
        expected = senderId to clock.instant() + CODE_PATIENCE
    }

    internal val awaitsContent get() = expected?.let { (_, end) -> clock.instant() < end } == true

    /** Ends what the user agreed to before. */
    internal fun withdrawConsent() {
        consent.withdraw()
        expected = null
    }

    internal fun online(server: String) {
        this.server = server
        resumeAt = Instant.MIN
        hasOffers = false
        if (restoredEnd == null) restoredEnd = clock.instant() + OFFER_PATIENCE
        background.launch { refreshOffers() }
        for (transfer in closing.value) if (transfer.server == server) background.launch { close(transfer) }
        pump()
    }

    /** Running transfers continue on their own after a short outage. */
    internal fun offline() {
        server = null
        offerList.value = emptyList()
    }

    internal fun tick() {
        cancelled.removeAll(core::cancel)
        shares.value = if (runningIds.value.isEmpty()) emptyMap() else core.progress()
        if (server != null && !hasOffers && !refreshing && clock.instant() >= nextOffers) background.launch { refreshOffers() }
        pump()
    }

    /** Reads the offer list again. The list of the core is the truth, and events are only hints. */
    internal suspend fun refreshOffers() {
        refreshAgain = true
        if (refreshing) return
        refreshing = true
        try {
            while (refreshAgain) {
                val server = server ?: break
                refreshAgain = false
                val list = core.call(request("pending_offers"))
                if (this.server != server) continue
                hasOffers = true
                show((list as JsonArray).mapNotNull(::parseOffer))
                pump()
            }
        } catch (_: CoreFailure) {
            // The next connection, event or attempt reads the list again.
            nextOffers = clock.instant() + RETRY_PAUSE
        } finally {
            refreshing = false
        }
    }

    /** Saves the jobs before anything reaches the relay, then starts what can start. */
    internal suspend fun enqueue(new: List<TransferJob>) {
        val ids = new.map { it.id }.toSet()
        unsaved += ids
        jobList.update { it + new }
        try {
            writer.save()
        } catch (error: Exception) {
            jobList.update { jobs -> jobs.filter { it.id !in ids } }
            throw error
        } finally {
            unsaved -= ids
        }
        pump()
    }

    internal suspend fun removeWorkFolder(path: String) = withContext(io) { vault.removeWorkFolder(path) }

    internal suspend fun flush() {
        writer.save()
        recentWriter.save()
        closingWriter.save()
    }

    /** The content of a one-time code waits here, but the core has not begun to send it. */
    val isStartingByCode get() = jobList.value.any { it.isOneTime && it.problem == null && it.id !in shares.value }

    /** The core knows the device of only one code at a time, also while the content of an entered code is on its way. */
    internal val isCodeBusy get() = isStartingByCode || awaitsContent

    internal fun isOnline(server: String) = this.server == server
    internal fun requireServer() = server ?: throw SessionException("SendCopy is not connected.")

    private suspend fun take(offer: IncomingOffer, all: Boolean) {
        val server = requireServer()
        dropOffer(offer)
        accepting += offer.transferId
        try {
            val folder = withContext(io) { vault.createWorkFolder(offer.transferId) }
            // Before the user can cancel the transfer, because that has to end the permission.
            if (all) consent.receiveAll(offer)
            // The name of the other device is used only when the file leaves this folder.
            enqueue(listOf(TransferJob.receive(offer, server, File(folder, "content").path, clock.instant())))
            if (offer.senderId == expected?.first) expected = null
        } catch (error: Exception) {
            if (all) consent.withdraw()
            if (this.server == server) offerList.update { it + offer }
            throw error
        } finally {
            accepting -= offer.transferId
        }
    }

    private fun dropOffer(offer: IncomingOffer) = offerList.update { offers -> offers.filter { it.transferId != offer.transferId } }

    private suspend fun show(offers: List<IncomingOffer>) {
        val known = offerList.value.map { it.transferId }.toSet()
        val ended = closing.value.map { it.id }.toSet()
        val open = offers.filter { offer -> offer.transferId !in accepting && offer.transferId !in ended && jobList.value.none { it.id == offer.transferId } }
        val (agreed, asked) = open.partition { it.transferId !in known && consent.covers(it, clock.instant()) }
        offerList.value = asked
        for (offer in agreed) {
            try {
                take(offer, all = false)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // Otherwise the permission would wait for this file and never end.
                consent.ended(offer.transferId, clock.instant())
                background.notify(error.text)
            }
        }
    }

    private fun pump() {
        val server = server ?: return
        if (clock.instant() < resumeAt) return
        for (job in jobList.value.filter { it.id !in unsaved && it.id !in leaving && (hasOffers || it.direction == TransferDirection.Send) }.startable(runningIds.value, server)) {
            runningIds.update { it + job.id }
            background.launch(SAVE_PROBLEM) { run(job) }
        }
    }

    private suspend fun run(job: TransferJob) {
        val outcome = try {
            TransferOutcome.Drop(if (job.direction == TransferDirection.Send) performSend(job) else performReceive(job))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: CoreFailure) {
            // performReceive may have changed the job meanwhile.
            latest(job).after(failure.error, isRestored = job.id in restored && restoredEnd?.let { clock.instant() < it } == true)
        } catch (error: Exception) {
            TransferOutcome.Hold(latest(job).stopped(error.text))
        }
        try {
            // The user cancelled when the core had just stopped by itself.
            if (job.id in cancelled && outcome !is TransferOutcome.Drop) {
                if (!latest(job).isSaved) close(job)
                settle(job, TransferOutcome.Drop(latest(job).discarded()))
            } else settle(job, outcome)
        } finally {
            pump()
        }
    }

    private suspend fun settle(job: TransferJob, outcome: TransferOutcome) {
        when (outcome) {
            TransferOutcome.Wait -> resumeAt = clock.instant() + RETRY_PAUSE
            is TransferOutcome.Hold -> {
                jobList.update { jobs -> jobs.map { if (it.id == job.id) outcome.job else it } }
                background.notify("${outcome.job.title}: ${outcome.job.problem}")
            }
            is TransferOutcome.Drop -> {
                jobList.update { jobs -> jobs.filter { it.id != job.id } }
                remember(listOf(job to outcome.end))
                outcome.end.message?.let(background::notify)
            }
        }
        runningIds.update { it - job.id }
        cancelled -= job.id
        if (outcome is TransferOutcome.Wait) return
        consent.ended(job.id, clock.instant())
        writer.save()
        if (outcome is TransferOutcome.Drop) removeWorkFolder(job.path)
    }

    fun clearRecent() {
        recentList.value = emptyList()
        background.launch(RECENT_PROBLEM) { recentWriter.save() }
    }

    private fun remember(ended: List<Pair<TransferJob, TransferEnd>>) {
        if (ended.isEmpty()) return
        val now = clock.instant()
        recentList.update { list -> list.adding(ended.map { (job, end) -> PastTransfer(job, end, now) }) }
        background.launch(RECENT_PROBLEM) { recentWriter.save() }
    }

    /** The user can cancel or choose another relay before the core has started the transfer. */
    private fun checkStart(job: TransferJob) {
        if (job.server != server) throw CoreFailure(CoreError("disconnected", "SendCopy is not connected."))
        if (job.id !in cancelled) return
        close(job)
        throw CoreFailure(CoreError("rejected", "Transfer cancelled.", CANCELLED))
    }

    private suspend fun performSend(job: TransferJob): TransferEnd {
        checkStart(job)
        core.call(request("send_file") {
            put("transferId", job.id)
            put("deviceId", job.peerId)
            put("path", job.path)
            put("name", job.name)
            put("content", if (job.isClipboard) CLIPBOARD else "file")
        }, CoreLane.Own)
        return TransferEnd(TransferResult.Done, "${job.peerName} received ${job.title}.")
    }

    private suspend fun performReceive(job: TransferJob): TransferEnd {
        var problem: CoreFailure? = null
        val receipt = try {
            checkStart(job)
            core.call(request("receive_file") {
                put("transferId", job.id)
                put("destination", job.path)
                // The file is copied to the shared folder at the end.
                if (!job.isClipboard) put("spareBytes", job.size)
            }, CoreLane.Own)
        } catch (failure: CoreFailure) {
            // What is already here is stored in any case.
            if (!holdsOnlyCopy(latest(job))) throw failure
            problem = failure
            JsonNull
        }
        if (!latest(job).isSaved) {
            savingIds.update { it + job.id }
            try {
                // The private copy stays until its content is in the saved history.
                if (job.isClipboard) unpack(job).let {
                    history.keep(it)
                    received.accept(it)
                } else history.keep(ClipEntry.files(listOf(publish(job)), job.peerName, clock.instant()))
                change(job) { it.copy(isSaved = true) }
            } finally {
                savingIds.update { it - job.id }
            }
        }
        problem?.let { throw it }
        val name = latest(job).stored?.name ?: job.title
        if (receipt.text("confirmation") == "saved_closed") return job.unconfirmed(name)
        if (receipt.text("confirmation") != "confirmed") throw CoreFailure(CoreError("delivery_unknown", "The sender has not been told yet."))
        return TransferEnd(TransferResult.Done, if (job.isClipboard) "Clipboard from ${job.peerName} received. ${received.hint}" else "$name saved in Downloads/SendCopy.")
    }

    private val TransferJob.isUnsavedClipboard get() = isClipboard && direction == TransferDirection.Receive && !isSaved

    /** The core gives a file its name when it is complete. Clipboard content that is not in the history may exist nowhere else then. */
    private suspend fun holdsOnlyCopy(job: TransferJob) =
        job.isUnsavedClipboard && withContext(io) { File(job.path).length() > 0 }

    /** Copies the file to the shared storage once, also when a later step fails and the user tries again. */
    private suspend fun publish(job: TransferJob) = latest(job).stored ?: withContext(io) {
        files.publish(File(job.path), ReceivedFile.safeName(job.name))
    }.also { stored -> change(job) { it.copy(stored = stored) } }

    /** The user gave the transfer up, but its content has arrived. */
    private suspend fun rescue(job: TransferJob) {
        try {
            history.keep(unpack(job))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            background.notify("${job.title}: ${error.text}")
        }
    }

    private suspend fun unpack(job: TransferJob): ClipEntry {
        val folder = File(File(job.path).parentFile, UUID.randomUUID().toString())
        withContext(io) { folder.mkdir() }
        try {
            val unpacked = core.call(request("unpack_clipboard_bundle") {
                put("path", job.path)
                put("directory", folder.path)
            }, CoreLane.Own) as JsonArray
            val parts = withContext(io) { unpacked.map { ClipPart(formatOf(it.text("format")!!), File(it.text("path")!!).readBytes()) } }
            return ClipEntry.content(parts, job.peerName, clock.instant())
        } finally {
            folder.deleteRecursively()
        }
    }

    private suspend fun change(job: TransferJob, change: (TransferJob) -> TransferJob) {
        jobList.update { jobs -> jobs.map { if (it.id == job.id) change(it) else it } }
        writer.save()
    }

    /** Ends a transfer for the other device too. */
    private fun close(job: TransferJob) {
        val transfer = ClosedTransfer(job.id, job.server)
        closing.update { (it - transfer + transfer).takeLast(MAX_CLOSING) }
        background.launch {
            try {
                closingWriter.save()
            } finally {
                if (job.server == server) close(transfer, job.path.takeIf { job.direction == TransferDirection.Receive })
            }
        }
    }

    private suspend fun close(transfer: ClosedTransfer, partial: String? = null) {
        try {
            core.call(request("discard_transfer") {
                put("transferId", transfer.id)
                if (partial != null) put("destination", partial)
            })
        } catch (failure: CoreFailure) {
            // The next connection tries again. Every other answer means that the relay has closed it.
            if (failure.error.isConnectionTrouble || failure.error.code == "delivery_unknown") return
        }
        // Otherwise the next start would find the transfer in its list again, and nothing would stop it.
        writer.save()
        closing.update { it - transfer }
        closingWriter.save()
    }

    private fun latest(job: TransferJob) = jobList.value.find { it.id == job.id } ?: job

    internal companion object {
        const val STORE = "open-transfers"
        const val RECENT = "recent-transfers"
        const val CLOSING = "closing-transfers"
        private const val MAX_CLOSING = 200
        private const val CANCELLED = "cancelled"
        private const val RECENT_PROBLEM = "The recent transfers could not be saved: "
        private const val SAVE_PROBLEM = "The transfer list could not be saved: "
        private val RETRY_PAUSE: Duration = Duration.ofSeconds(5)
        private val CODE_PATIENCE: Duration = Duration.ofMinutes(2)
        private val OFFER_PATIENCE: Duration = Duration.ofMinutes(2)

        private const val CLIPBOARD = "clipboard"

        /** Null for an offer that this version does not understand, so that it does not hide the others. */
        private fun parseOffer(offer: JsonElement): IncomingOffer? = IncomingOffer(
            transferId = offer.text("transferId") ?: return null,
            fileName = offer.text("fileName") ?: return null,
            fileSize = offer.number("fileSize")?.toLong() ?: return null,
            senderId = offer.text("senderDeviceId") ?: return null,
            senderName = offer.text("senderDeviceName") ?: "Device",
            isClipboard = offer.text("content") == CLIPBOARD,
            needsApproval = offer.flag("needsApproval") != false,
        )
    }
}
