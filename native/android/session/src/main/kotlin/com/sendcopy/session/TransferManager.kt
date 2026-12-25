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
import com.sendcopy.domain.TransferRoute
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
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.put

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
) {
    private val jobList = MutableStateFlow(saved.map { it.restored(clock.instant()) })
    private val runningIds = MutableStateFlow(emptySet<String>())
    private val savingIds = MutableStateFlow(emptySet<String>())
    private val shares = MutableStateFlow(emptyMap<String, RunProgress>())
    private val offerList = MutableStateFlow(emptyList<IncomingOffer>())
    private val recentList = MutableStateFlow(savedRecent)
    private val writer = StateWriter(jobList, io) { vault.saveJson(STORE, it) }
    private val recentWriter = StateWriter(recentList, io) { vault.saveJson(RECENT, it) }

    /** Nothing may reach the relay under an ID that is not on disk. */
    private val unsaved = mutableSetOf<String>()
    /** Offers whose jobs are not in the list yet. */
    private val accepting = mutableSetOf<String>()
    private var server: String? = null
    private var resumeAt = Instant.MIN
    private var refreshing = false
    private var refreshAgain = false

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
    /** Offers that wait for an answer, exactly as the relay lists them. */
    val offers: StateFlow<List<IncomingOffer>> = offerList.asStateFlow()
    /** True while files are copied before they can be sent. */
    val isPreparing: StateFlow<Boolean> = outbox.isPreparing.asStateFlow()

    /** Sends all items, or none of them when one cannot be sent. */
    suspend fun send(items: List<Outgoing>, peer: Peer) = background.complete {
        val server = requireServer()
        val prepared = outbox.prepare(items)
        try {
            enqueue(prepared.map { TransferJob.send(it.path, it.name, peer, server, clock.instant()) })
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
            core.call(request("reject_resumable") { put("transferId", offer.transferId) })
        } catch (error: Exception) {
            background.launch { refreshOffers() }
            throw error
        }
    }

    /** Stops a running transfer. A waiting one is discarded. */
    fun cancel(id: String) = if (id in runningIds.value) core.cancel(id) else discard(setOf(id))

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
        val gone = jobList.value.filter { it.id in ids && it.id !in runningIds.value }
        jobList.update { it - gone.toSet() }
        remember(gone.map { it to it.discarded() })
        for (job in gone) {
            consent.ended(job.id, clock.instant())
            // A saved transfer is complete, so there is nothing to end.
            if (!job.isSaved) background.launch { tellRelay(job) }
        }
        background.launch(SAVE_PROBLEM) {
            writer.save()
            for (job in gone) removeWorkFolder(job.path)
        }
    }

    internal fun online(server: String) {
        this.server = server
        resumeAt = Instant.MIN
        background.launch { refreshOffers() }
        pump()
    }

    /** Running transfers continue on their own after a short outage. */
    internal fun offline() {
        server = null
        offerList.value = emptyList()
    }

    internal fun tick() {
        shares.value = if (runningIds.value.isEmpty()) emptyMap() else core.progress()
        pump()
    }

    /** Reads the offer list again. The relay's list is the truth, and events are only hints. */
    internal suspend fun refreshOffers() {
        refreshAgain = true
        if (refreshing) return
        refreshing = true
        try {
            while (refreshAgain) {
                val server = server ?: break
                refreshAgain = false
                val list = core.call(request("pending_offers"))
                if (this.server == server) show((list as JsonArray).mapNotNull(::parseOffer))
            }
        } catch (_: CoreFailure) {
            // The next connection or event reads the list again.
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
    }

    internal fun requireServer() = server ?: throw SessionException("SendCopy is not connected.")

    private suspend fun take(offer: IncomingOffer, all: Boolean) {
        val server = requireServer()
        dropOffer(offer)
        accepting += offer.transferId
        try {
            val folder = withContext(io) { vault.createWorkFolder(offer.transferId) }
            // The name of the other device is used only when the file leaves this folder.
            enqueue(listOf(TransferJob.receive(offer, server, File(folder, "content").path, clock.instant())))
            if (all) consent.receiveAll(offer)
        } catch (error: Exception) {
            if (this.server == server) offerList.update { it + offer }
            throw error
        } finally {
            accepting -= offer.transferId
        }
    }

    private fun dropOffer(offer: IncomingOffer) = offerList.update { offers -> offers.filter { it.transferId != offer.transferId } }

    private suspend fun show(offers: List<IncomingOffer>) {
        val known = offerList.value.map { it.transferId }.toSet()
        val open = offers.filter { offer -> offer.transferId !in accepting && jobList.value.none { it.id == offer.transferId } }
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
        for (job in jobList.value.filter { it.id !in unsaved }.startable(runningIds.value, server)) {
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
            latest(job).after(failure.error)
        } catch (error: Exception) {
            TransferOutcome.Hold(latest(job).stopped(error.text))
        }
        try {
            settle(job, outcome)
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

    private suspend fun performSend(job: TransferJob): TransferEnd {
        core.call(request("send_resumable_file") {
            put("transferId", job.id)
            put("targetDeviceId", job.peerId)
            put("name", job.name)
            put("path", job.path)
            put("route", job.route.wireName)
            job.oneTimeCode?.let { put("oneTimeCode", it) }
        }, CoreLane.Own)
        return TransferEnd(TransferResult.Done, "${job.peerName} received ${job.title}.")
    }

    private suspend fun performReceive(job: TransferJob): TransferEnd {
        val offer = Json.parseToJsonElement(job.offer ?: throw SessionException("The saved offer is not valid."))
        val receipt = core.call(request("receive_resumable_file") {
            put("offer", offer)
            put("destination", job.path)
            // The file is copied to the shared folder at the end.
            if (!job.isBundle) put("spareBytes", offer.number("fileSize")?.toLong() ?: 0)
        }, CoreLane.Own)
        if (!latest(job).isSaved) {
            savingIds.update { it + job.id }
            try {
                // The private copy stays until its content is in the saved history.
                if (job.isBundle) unpack(job).let {
                    history.keep(it)
                    received.accept(it)
                } else history.keep(ClipEntry.files(listOf(publish(job)), job.peerName, clock.instant()))
                change(job) { it.copy(isSaved = true) }
            } finally {
                savingIds.update { it - job.id }
            }
        }
        val name = latest(job).stored?.name ?: job.title
        if (receipt.text("confirmation") == "saved_closed") return job.unconfirmed(name)
        if (receipt.text("confirmation") != "confirmed") throw CoreFailure(CoreError("delivery_unknown", "The sender has not been told yet."))
        return TransferEnd(TransferResult.Done, if (job.isBundle) "Clipboard from ${job.peerName} received. ${received.hint}" else "$name saved in Downloads/SendCopy.")
    }

    /** Copies the file to the shared storage once, also when a later step fails and the user tries again. */
    private suspend fun publish(job: TransferJob) = latest(job).stored ?: withContext(io) {
        files.publish(File(job.path), ReceivedFile.safeName(job.name))
    }.also { stored -> change(job) { it.copy(stored = stored) } }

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

    private suspend fun tellRelay(job: TransferJob) {
        try {
            core.call(request("discard_resumable") { put("transferId", job.id) })
        } catch (_: CoreFailure) {
            // The relay ends the transfer after its time limit.
        }
    }

    private fun latest(job: TransferJob) = jobList.value.find { it.id == job.id } ?: job

    internal companion object {
        const val STORE = "transfers"
        const val RECENT = "recent-transfers"
        private const val RECENT_PROBLEM = "The recent transfers could not be saved: "
        private const val SAVE_PROBLEM = "The transfer list could not be saved: "
        private val RETRY_PAUSE: Duration = Duration.ofSeconds(5)

        private val TransferRoute.wireName get() = when (this) {
            TransferRoute.Paired -> "paired"
            TransferRoute.Known -> "known"
            TransferRoute.OneTime -> "one-time"
        }

        /** Null for an offer that this version does not understand, so that it does not hide the others. */
        private fun parseOffer(offer: JsonElement): IncomingOffer? = IncomingOffer(
            transferId = offer.text("transferId") ?: return null,
            fileName = offer.text("fileName") ?: return null,
            fileSize = offer.number("fileSize")?.toLong() ?: return null,
            senderId = offer.text("senderDeviceId") ?: return null,
            senderName = offer.text("senderDeviceName") ?: "Device",
            route = TransferRoute.entries.find { it.wireName == offer.text("route") } ?: return null,
            raw = offer.toString(),
            needsApproval = ((offer as JsonObject)["needsApproval"] as? JsonPrimitive)?.booleanOrNull != false,
        )
    }
}
