package com.sendcopy.domain

import java.time.Duration
import java.time.Instant

/** Permission that the user already gave, so that an offer needs no second question. */
class ReceiveConsent {
    private var sender: String? = null
    private var until = Instant.MIN
    /**
     * Unfinished transfers under "Receive all". A transfer that the user accepted alone is not here,
     * so it can never extend an old permission.
     */
    private val open = mutableSetOf<String>()

    /** The user chose "Receive all" on this offer. It covers further files of the sender until a pause of two minutes. */
    fun receiveAll(offer: IncomingOffer) {
        open.clear()
        open += offer.transferId
        sender = offer.senderId
    }

    /** Whether the user already agreed to this offer. */
    fun covers(offer: IncomingOffer, now: Instant): Boolean {
        if (!offer.needsApproval) return true
        // Clipboard content that needs an answer always needs its own.
        if (offer.isClipboard || offer.senderId != sender || (open.isEmpty() && now >= until)) return false
        open += offer.transferId
        return true
    }

    /** Call this when a received transfer finished, stopped or was discarded. */
    fun ended(transferId: String, now: Instant) {
        if (open.remove(transferId)) until = now + PAUSE
    }

    /** Ends the permission, for example when the user disconnects. */
    fun withdraw() {
        sender = null
    }

    private companion object {
        val PAUSE: Duration = Duration.ofMinutes(2)
    }
}
