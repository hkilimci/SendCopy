package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.OneTimeShare
import com.sendcopy.domain.Outgoing
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.put

/** Exchanges content with a device that is not in the group. Neither device needs a group. */
class OneTimeCodes internal constructor(
    private val core: Core,
    private val history: HistoryLibrary,
    private val transfers: TransferManager,
    private val clock: Clock,
    private val background: Background,
    private val received: ReceivedClips,
) {
    private val shared = MutableStateFlow<OneTimeShare?>(null)
    private var nextCheck = Instant.MIN
    private var checking = false
    private var creating = false

    /** The code that waits for another device. */
    val share: StateFlow<OneTimeShare?> = shared.asStateFlow()

    /** Creates a code. It carries one file or one clipboard item. */
    suspend fun share(items: List<Outgoing>) = background.complete {
        if (shared.value != null || creating) throw SessionException("Cancel the current one-time code first.")
        if (items.size != 1) throw SessionException("A one-time code can carry one item.")
        val server = transfers.requireServer()
        creating = true
        try {
            val content = transfers.outbox.prepare(items).single()
            try {
                val created = core.call(request("create_one_time_file") {
                    put("name", content.name)
                    put("fileSize", content.size)
                })
                // The connection may have ended meanwhile, and the code with it.
                transfers.requireServer()
                val expires = clock.instant().plusSeconds(created.number("validitySeconds")?.toLong() ?: 60)
                val code = created.text("code") ?: throw SessionException("The relay sent no code.")
                shared.value = OneTimeShare(code, expires, content.title, server, content.path, content.name)
            } catch (error: Exception) {
                transfers.removeWorkFolder(content.path)
                throw error
            }
        } finally {
            creating = false
        }
    }

    /** The relay keeps the code until it expires, but nothing is sent after this. */
    fun cancel() {
        val share = shared.value ?: return
        shared.value = null
        background.launch { transfers.removeWorkFolder(share.path) }
    }

    /** Enters a code from another device. Text arrives at once, and a file arrives as a transfer that needs no further answer. */
    suspend fun claim(input: String) = background.complete {
        val code = OneTimeShare.normalizeCode(input)
        if (code.length != OneTimeShare.CODE_LENGTH) throw SessionException("A one-time code has ${OneTimeShare.CODE_LENGTH} digits.")
        transfers.requireServer()
        val claim = core.call(request("claim_one_time_transfer") { put("code", code) })
        val sender = claim.text("senderDeviceName") ?: "the sender"
        val text = claim.text("text")
        val creator = claim.text("creatorDeviceId")
        if (!text.isNullOrEmpty()) {
            // Until the confirmation the same code returns the text again.
            val entry = ClipEntry.content(listOf(ClipPart.text(text)), sender, clock.instant())
            history.keep(entry)
            received.accept(entry)
            core.call(request("confirm_one_time_text") { put("code", code) })
            background.notify("Received text from $sender. ${received.hint}")
        } else if (creator != null) {
            transfers.consent.codeEntered(creator, clock.instant())
            background.notify("Code accepted. Waiting for $sender…")
            transfers.refreshOffers()
        }
    }

    internal fun tick() {
        val share = shared.value ?: return
        val now = clock.instant()
        if (now > share.expires + GRACE && now >= nextCheck) background.launch { check() }
    }

    /** Another device entered the code: the content becomes a normal transfer. */
    internal suspend fun claimed(claim: JsonElement) {
        val share = shared.value ?: return
        val receiver = claim.text("receiverDeviceId") ?: return
        if (claim.text("code") != share.code) return
        // At once, because the event and the check can both report the claim.
        shared.value = null
        try {
            transfers.enqueue(listOf(share.claimedBy(receiver, claim.text("receiverDeviceName") ?: "the other device", clock.instant())))
        } catch (error: Exception) {
            // The next check tries again.
            shared.compareAndSet(null, share)
            throw error
        }
    }

    /** Finds a claim whose event got lost, and ends the code after its time. */
    internal suspend fun check() {
        val share = shared.value ?: return
        if (checking) return
        checking = true
        nextCheck = clock.instant() + CHECK_PAUSE
        try {
            val state = core.call(request("one_time_status") { put("code", share.code) })
            if (state.text("receiverDeviceId") != null) claimed(state) else expire(share)
        } catch (failure: CoreFailure) {
            // Without an answer of the relay, the next check asks again.
            if (failure.error.reason == "unavailable") expire(share)
        } finally {
            checking = false
        }
    }

    private fun expire(share: OneTimeShare) {
        if (shared.value != share || clock.instant() <= share.expires) return
        cancel()
        background.notify("The one-time code expired.")
    }

    private companion object {
        /** The other device may enter the code in the last second, and its event can arrive late. */
        val GRACE: Duration = Duration.ofSeconds(3)
        val CHECK_PAUSE: Duration = Duration.ofSeconds(5)
    }
}
