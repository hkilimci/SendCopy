package com.sendcopy.domain

import java.time.Duration
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class ReceiveConsentTest {
    private val now = Instant.parse("2026-12-23T09:00:00Z")
    private val consent = ReceiveConsent()

    private fun after(minutes: Long, seconds: Long = 0) = now + Duration.ofMinutes(minutes).plusSeconds(seconds)
    private fun offer(id: String, sender: String = "x", route: TransferRoute = TransferRoute.Paired, name: String = "a.txt") =
        IncomingOffer(id, name, 1, sender, "Peer", route, "{}")

    @Test
    fun `Nothing is covered without an answer`() {
        assertFalse(consent.covers(offer("1"), now))
        assertFalse(consent.covers(offer("1", route = TransferRoute.OneTime), now))
    }

    @Test
    fun `Code covers one transfer of its sender`() {
        consent.codeEntered("x", now)
        assertFalse(consent.covers(offer("1", "y", TransferRoute.OneTime), now))
        assertFalse(consent.covers(offer("1"), now))
        assertTrue(consent.awaitsCodeTransfer(after(9)))
        assertTrue(consent.covers(offer("1", route = TransferRoute.OneTime), after(9)))
        assertFalse(consent.awaitsCodeTransfer(after(9)))
        assertFalse(consent.covers(offer("2", route = TransferRoute.OneTime), after(9)))
        consent.codeEntered("x", now)
        assertFalse(consent.covers(offer("3", route = TransferRoute.OneTime), after(10)))
    }

    @Test
    fun `Receive all lasts until a pause`() {
        consent.receiveAll(offer("1"))
        // A large file can take longer than the pause.
        assertTrue(consent.covers(offer("2"), after(60)))
        consent.ended("1", after(60))
        consent.ended("2", after(120))
        assertFalse(consent.covers(offer("3", "y"), after(120)))
        assertFalse(consent.covers(offer("3", name = TransferJob.BUNDLE_NAME), after(120)))
        assertTrue(consent.covers(offer("3"), after(121, 59)))
        consent.ended("3", after(180))
        assertFalse(consent.covers(offer("4"), after(182)))
    }

    @Test
    fun `Single accept does not revive an old permission`() {
        consent.receiveAll(offer("1"))
        consent.ended("1", now)
        assertFalse(consent.covers(offer("2"), after(60)))
        // The user accepts only this file.
        consent.ended("2", after(60))
        assertFalse(consent.covers(offer("3"), after(60)))
    }

    @Test
    fun `Devices of the group need no answer`() {
        assertTrue(consent.covers(offer("1").copy(needsApproval = false), now))
        assertTrue(consent.covers(offer("2", name = TransferJob.BUNDLE_NAME).copy(needsApproval = false), now))
        // A code is always needed where the relay asks for one.
        assertFalse(consent.covers(offer("3", route = TransferRoute.OneTime).copy(needsApproval = false), now))
    }

    @Test
    fun `Withdraw ends every permission`() {
        consent.codeEntered("x", now)
        consent.receiveAll(offer("1"))
        consent.withdraw()
        assertFalse(consent.covers(offer("2"), now))
        assertFalse(consent.covers(offer("2", route = TransferRoute.OneTime), now))
    }
}
