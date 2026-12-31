package com.sendcopy.session

import com.sendcopy.domain.OneTimeShare
import com.sendcopy.domain.Outgoing
import com.sendcopy.domain.Peer
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Sends one item to a device that is not in the group. Neither device needs a group. */
class OneTimeCodes internal constructor(
    private val core: Core,
    private val transfers: TransferManager,
    private val meetings: Meetings,
    private val clock: Clock,
    private val background: Background,
) {
    private val shared = MutableStateFlow<OneTimeShare?>(null)
    /** The device that used the code, while its transfer is not saved. */
    private var receiver: Peer? = null
    private var claiming = false
    private var creating = false
    /** Another device used the code, so it waits for the end of the meeting. Null before that. */
    private var usedEnd: Instant? = null

    init {
        meetings.hasOneTimeCode = { creating || claiming || shared.value != null }
        meetings.isCodeStarting = { transfers.isCodeBusy }
        meetings.whenCodeUsed = { if (it == shared.value?.code?.code && usedEnd == null) usedEnd = clock.instant() + MEETING_PATIENCE }
    }

    /** The code that waits for another device. */
    val share: StateFlow<OneTimeShare?> = shared.asStateFlow()

    /** Creates a code. It carries one file or one clipboard item. */
    suspend fun share(items: List<Outgoing>) = background.complete {
        if (meetings.hasOneTimeCode()) throw SessionException("Cancel the current one-time code first.")
        if (meetings.hasGroupCode) throw SessionException("Close the code of your group first.")
        if (transfers.isCodeBusy) throw SessionException(STARTING)
        if (items.size != 1) throw SessionException("A one-time code can carry one item.")
        val server = transfers.requireServer()
        creating = true
        try {
            val content = transfers.outbox.prepare(items).single()
            try {
                val code = core.call(request("create_one_time_code")).shownCode(clock)
                // The connection may have ended meanwhile, and the code with it.
                if (!transfers.isOnline(server)) {
                    meetings.hideCode()
                    throw SessionException("SendCopy is not connected.")
                }
                shared.value = OneTimeShare(code, content.title, server, content.path, content.name, content.isClipboard)
            } catch (error: Exception) {
                transfers.removeWorkFolder(content.path)
                throw error
            }
        } finally {
            creating = false
        }
    }

    /** Nothing is sent after this. */
    fun cancel() {
        val code = shared.value?.code?.code ?: return
        end()
        background.launch {
            meetings.hideCode()
            meetings.cancel(code)
        }
    }

    internal fun tick() {
        val share = shared.value ?: return
        if (receiver != null) background.launch { claim() }
        // A device that used the code in time still gets the content, also when the connection was lost meanwhile.
        else if (clock.instant() > (usedEnd ?: (share.code.expires + GRACE))) {
            cancel()
            background.notify("The one-time code expired.")
        }
    }

    /** The other device used the code, or something went wrong. The code is over in both cases. */
    internal suspend fun over(meeting: MeetingEnd) {
        // A late event can be about an earlier code, and its content is gone.
        if (meeting.code == null || shared.value?.code?.code != meeting.code) return
        if (meeting.peer == null) return end()
        receiver = meeting.peer
        claim()
    }

    /** Forgets the code and its content. */
    internal fun end() {
        val share = shared.value ?: return
        shared.value = null
        receiver = null
        usedEnd = null
        background.launch { transfers.removeWorkFolder(share.path) }
    }

    /** The content becomes a normal transfer. If it cannot be saved, the next [tick] tries again. */
    private suspend fun claim() {
        val share = shared.value ?: return
        val receiver = receiver ?: return
        claiming = true
        // From now on the content belongs to the transfer, and only that can be cancelled.
        shared.value = null
        this.receiver = null
        try {
            transfers.enqueue(listOf(share.claimedBy(receiver, clock.instant())))
            usedEnd = null
        } catch (error: Exception) {
            shared.value = share
            this.receiver = receiver
            throw error
        } finally {
            claiming = false
        }
    }

    internal companion object {
        const val STARTING = "Wait until the content of the last one-time code is on its way."
        /** The other device may use the code in the last second, and its request can arrive late. */
        private val GRACE: Duration = Duration.ofSeconds(3)
        /** A meeting never takes longer, so its end got lost. */
        private val MEETING_PATIENCE: Duration = Duration.ofMinutes(10)
    }
}
