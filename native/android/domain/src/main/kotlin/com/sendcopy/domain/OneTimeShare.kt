package com.sendcopy.domain

import java.time.Instant

/** Content that waits until another device enters its code. */
data class OneTimeShare(val code: String, val expires: Instant, val title: String, val server: String, val path: String, val name: String) {
    /** The content becomes a normal transfer to the device that entered the code. */
    fun claimedBy(receiverId: String, receiverName: String, now: Instant) = TransferJob(
        id = TransferJob.newId(), server = server, direction = TransferDirection.Send, path = path, name = name,
        peerId = receiverId, peerName = receiverName, started = now, route = TransferRoute.OneTime, oneTimeCode = code,
    )

    companion object {
        const val CODE_LENGTH = 6

        /** Keeps digits only, so a code that was copied as "123 456" works. */
        fun normalizeCode(input: String) = input.filter { it in '0'..'9' }.take(CODE_LENGTH)
    }
}
