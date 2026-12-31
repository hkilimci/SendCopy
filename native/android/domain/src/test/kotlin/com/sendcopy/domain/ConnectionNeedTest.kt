package com.sendcopy.domain

import java.time.Duration
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class ConnectionNeedTest {
    private val now = Instant.parse("2026-12-23T09:00:00Z")
    private val job = TransferJob.send("p", "a.txt", false, Peer("x", "Mac", "macos", true), "s", now)
    private val offer = IncomingOffer("1", "a.txt", 1, "x", "Mac")

    @Test
    fun `Phone is quiet when nobody needs it`() {
        val need = ConnectionNeed.of(now, isAppVisible = false)
        assertFalse(need.isConnectionNeeded)
        assertFalse(need.isServiceNeeded)
    }

    @Test
    fun `Visible app is connected without a service`() {
        val need = ConnectionNeed.of(now, isAppVisible = true)
        assertTrue(need.isConnectionNeeded)
        assertFalse(need.isServiceNeeded)
    }

    @Test
    fun `Open work runs in a service, also before the app leaves the screen`() {
        for (visible in listOf(true, false)) {
            val need = ConnectionNeed.of(now, visible, jobs = listOf(job), offers = listOf(offer))
            assertEquals(setOf(BackgroundWork.Transfer, BackgroundWork.Offer), need.work)
            assertTrue(need.isConnectionNeeded && need.isServiceNeeded)
        }
    }

    @Test
    fun `Stopped transfer does not hold the connection`() =
        assertFalse(ConnectionNeed.of(now, isAppVisible = false, jobs = listOf(job.stopped("why"))).isConnectionNeeded)

    @Test
    fun `Transfer without a network does not hold the service forever`() {
        fun need(minutes: Long) = ConnectionNeed.of(now, isAppVisible = false, jobs = listOf(job), offlineSince = now - Duration.ofMinutes(minutes))
        assertTrue(need(9).isServiceNeeded)
        assertFalse(need(10).isServiceNeeded)
        assertTrue(ConnectionNeed.of(now, isAppVisible = false, isPreparing = true).isServiceNeeded)
    }

    @Test
    fun `Codes keep the connection in both directions`() {
        val share = OneTimeShare(ShownCode("q", "123456", now), "Clipboard", "s", "p", "n", isClipboard = true)
        assertEquals(setOf(BackgroundWork.OneTimeCode), ConnectionNeed.of(now, isAppVisible = false, share = share).work)
        assertEquals(setOf(BackgroundWork.OneTimeCode), ConnectionNeed.of(now, isAppVisible = false, awaitsContent = true).work)
    }

    @Test
    fun `Meeting another device keeps the connection`() {
        fun work(purpose: MeetingPurpose) = ConnectionNeed.of(now, isAppVisible = false, meeting = Meeting(MeetingStage.Waiting, purpose, MeetingRole.Guest)).work
        assertEquals(setOf(BackgroundWork.Joining), work(MeetingPurpose.Join))
        assertEquals(setOf(BackgroundWork.OneTimeCode), work(MeetingPurpose.Transfer))
    }

    @Test
    fun `Verification code connects a hidden phone`() {
        val need = ConnectionNeed.of(now, isAppVisible = false, hasVerificationCode = true)
        assertEquals(setOf(BackgroundWork.AutoSend), need.work)
        assertTrue(need.isConnectionNeeded && need.isServiceNeeded)
    }

    @Test
    fun `Stay reachable needs somebody who can send`() {
        fun need(hasSenders: Boolean) = ConnectionNeed.of(now, isAppVisible = false, staysReachable = true, hasSenders = hasSenders)
        assertEquals(setOf(BackgroundWork.StayReachable), need(true).work)
        assertFalse(need(false).isConnectionNeeded)
    }
}
