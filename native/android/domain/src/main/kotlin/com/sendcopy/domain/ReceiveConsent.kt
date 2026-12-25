package com.sendcopy.domain

import java.time.Duration
import java.time.Instant

/** Permission that the user already gave, so that an offer needs no second question. */
class ReceiveConsent {
    private class EnteredCode(val senderId: String, val until: Instant)

    private var code: EnteredCode? = null
    private var sender: String? = null
    private var until = Instant.MIN
    /**
     * Unfinished transfers under "Receive all". A transfer that the user accepted alone is not here,
     * so it can never extend an old permission.
     */
    private val open = mutableSetOf<String>()

    /** The user entered a one-time code. It covers one transfer of that sender. */
    fun codeEntered(senderId: String, now: Instant) {
        code = EnteredCode(senderId, now + CODE_WINDOW)
    }

    /** Whether the file of an entered code is still expected. */
    fun awaitsCodeTransfer(now: Instant) = code?.let { now < it.until } ?: false

    /** The user chose "Receive all" on this offer. It covers further files of the sender until a pause of two minutes. */
    fun receiveAll(offer: IncomingOffer) {
        open.clear()
        open += offer.transferId
        sender = offer.senderId
    }

    /** Whether the user already agreed to this offer. A yes uses up a one-time code. */
    fun covers(offer: IncomingOffer, now: Instant): Boolean {
        if (offer.route == TransferRoute.OneTime) {
            if (code?.senderId != offer.senderId || !awaitsCodeTransfer(now)) return false
            code = null
            return true
        }
        if (!offer.needsApproval) return true
        // Clipboard content that needs an answer always needs its own.
        if (offer.isBundle || offer.senderId != sender || (open.isEmpty() && now >= until)) return false
        open += offer.transferId
        return true
    }

    /** Call this when a received transfer finished, stopped or was discarded. */
    fun ended(transferId: String, now: Instant) {
        if (open.remove(transferId)) until = now + PAUSE
    }

    /** Ends every permission, for example when the user disconnects. */
    fun withdraw() {
        code = null
        sender = null
    }

    private companion object {
        val CODE_WINDOW: Duration = Duration.ofMinutes(10)
        val PAUSE: Duration = Duration.ofMinutes(2)
    }
}
