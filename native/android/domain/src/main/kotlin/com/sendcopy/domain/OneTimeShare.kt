package com.sendcopy.domain

import java.time.Instant

/** Content that waits until another device enters or scans its code. */
data class OneTimeShare(val code: ShownCode, val title: String, val server: String, val path: String, val name: String, val isClipboard: Boolean) {
    /** The content becomes a normal transfer to the device that used the code. */
    fun claimedBy(receiver: Peer, now: Instant) = TransferJob.send(path, name, isClipboard, receiver, server, now).copy(isOneTime = true)
}
