package com.sendcopy.domain

import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class MeetingTest {
    private fun host(stage: MeetingStage) = Meeting(stage, MeetingPurpose.Join, MeetingRole.Host)

    @Test
    fun `Only a typed number needs an answer on the other device`() {
        assertFalse(host(MeetingStage.Finishing).after(null).isNumberAccepted)
        assertFalse(host(MeetingStage.Finishing).after(host(MeetingStage.Waiting)).isNumberAccepted)
        val finishing = host(MeetingStage.Finishing).after(host(MeetingStage.EnterNumber))
        assertTrue(finishing.isNumberAccepted)
        // The core tells the same stage again.
        assertTrue(host(MeetingStage.Finishing).after(finishing).isNumberAccepted)
        assertFalse(host(MeetingStage.Finishing).copy(role = MeetingRole.Guest).after(host(MeetingStage.EnterNumber)).isNumberAccepted)
    }

    @Test
    fun `Only a QR code of SendCopy is taken from a picture`() {
        assertTrue(Meeting.isQrCode("SENDCOPY1:AbC_-9"))
        for (other in listOf("", "river-stone-cloud-lamp", "https://example.com/SENDCOPY1:")) assertFalse(Meeting.isQrCode(other), other)
    }

    @Test
    fun `Senders are the group and saved devices that may send`() {
        fun saved(rule: DeviceRule) = DeviceList(saved = listOf(KnownDevice("x", "X", "ios", true, rule)))
        assertFalse(DeviceList().hasSenders)
        assertTrue(DeviceList(DeviceGroup(null, emptyList())).hasSenders)
        assertEquals(listOf(true, true, false), listOf(DeviceRule.Ask, DeviceRule.Allow, DeviceRule.of("new")).map { saved(it).hasSenders })
    }

    @Test
    fun `Only computers get verification codes`() =
        assertEquals(listOf(true, true, false, false, false), listOf("macos", "Windows", "ios", "android", "linux").map { Peer("x", "X", it, true).isComputer })

    @Test
    fun `Text that did not arrive has a reason`() {
        assertNull(Delivery.of("received").problem("Mac"))
        assertEquals("Mac has to accept the text.", Delivery.of("waiting").problem("Mac"))
        assertEquals("Mac is offline.", Delivery.of("offline").problem("Mac"))
        for (state in listOf("unconfirmed", "something new", null)) assertEquals("Mac may not have received the text.", Delivery.of(state).problem("Mac"))
    }

    @Test
    fun `Digits are read as people write them`() {
        assertEquals("123456", SixDigits.read(" 123-456 7"))
        assertEquals("12", SixDigits.read("12a٣"))
        assertEquals(listOf(true, false), listOf("123 456", "123 45").map(SixDigits::isComplete))
        assertEquals("123 456", SixDigits.show("123456"))
    }

    @Test
    fun `Used code becomes a transfer`() {
        val share = OneTimeShare(ShownCode("SENDCOPY1:x", "123456", Instant.EPOCH), "Clipboard", "s", "p", TransferJob.BUNDLE_NAME, isClipboard = true)
        val job = share.claimedBy(Peer("x", "Mac", "macos", true), Instant.EPOCH)
        assertEquals(listOf(true, true, "x", "Mac", "p"), listOf(job.isOneTime, job.isClipboard, job.peerId, job.peerName, job.path))
    }
}
