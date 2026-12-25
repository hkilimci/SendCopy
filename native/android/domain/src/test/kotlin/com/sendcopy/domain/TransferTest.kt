package com.sendcopy.domain

import java.time.Instant
import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue

class TransferTest {
    private fun job(id: String, direction: TransferDirection, peer: String) =
        TransferJob(id = id, server = "s", direction = direction, path = "folder/a.txt", name = "a.txt", peerId = peer, peerName = "Peer", started = Instant.EPOCH)

    private val send = job("1", TransferDirection.Send, "x")
    private val receive = job("2", TransferDirection.Receive, "x")

    private fun TransferJob.after(code: String, reason: String? = null) = after(CoreError(code, "why", reason))
    private fun failed(note: String) = TransferOutcome.Drop(TransferEnd(TransferResult.Failed, "a.txt: $note", note))
    private fun held(outcome: TransferOutcome) = assertIs<TransferOutcome.Hold>(outcome).job

    @Test
    fun `One file per receiver but other devices at once`() {
        val jobs = listOf(send, job("3", TransferDirection.Send, "x"), job("4", TransferDirection.Send, "y"), receive, job("5", TransferDirection.Receive, "x"))
        fun List<TransferJob>.ids(vararg running: String) = startable(running.toSet(), "s").map { it.id }
        assertEquals(listOf("1", "4", "2", "5"), jobs.ids())
        assertEquals(listOf("4", "5"), jobs.ids("1", "2"))
        assertEquals(listOf("3", "4", "2", "5"), (listOf(send.stopped("why")) + jobs.drop(1)).ids())
        assertTrue(jobs.startable(emptySet(), "other").isEmpty())
    }

    @Test
    fun `Connection trouble continues without the user`() {
        for (code in listOf("transport", "disconnected", "timeout", "busy")) assertEquals(TransferOutcome.Wait, send.after(code), code)
        assertEquals(TransferOutcome.Wait, send.after("retry_later", "rate_limited"))
    }

    @Test
    fun `Uncertain delivery keeps the ID`() = assertEquals(send.id, held(send.after("delivery_unknown")).id)

    @Test
    fun `Closed transfer needs a new ID to send again`() {
        for (reason in listOf("declined", "peer_cancelled", "not_accepted", "expired", "unavailable")) {
            val next = held(send.after("rejected", reason))
            assertNotEquals(send.id, next.id, reason)
            assertEquals(send.copy(id = next.id, problem = "why"), next)
            assertEquals(failed("why"), receive.after("rejected", reason))
        }
    }

    @Test
    fun `Saved content always ends as saved`() {
        val saved = receive.copy(isSaved = true)
        for (reason in listOf("unavailable", "peer_cancelled", "storage"))
            assertEquals(TransferOutcome.Drop(TransferEnd(TransferResult.Done, "a.txt saved. ${receive.peerName} may not know that it arrived.", "${receive.peerName} may not know that it arrived.")), saved.after("rejected", reason))
        assertEquals(TransferOutcome.Wait, saved.after("disconnected"))
        assertTrue(held(saved.after("delivery_unknown")).isSaved)
    }

    @Test
    fun `Used code cannot send again`() {
        val shared = send.copy(route = TransferRoute.OneTime, oneTimeCode = "123456")
        assertEquals(failed("why Create a new code to send it again."), shared.after("rejected", "declined"))
        assertEquals(failed("The code has ended. Create a new code to send it again."), shared.after("rejected", "claim_unavailable"))
        assertEquals(TransferOutcome.Wait, shared.after("disconnected"))
    }

    @Test
    fun `Cancelled transfer leaves the list`() =
        assertEquals(TransferOutcome.Drop(TransferEnd(TransferResult.Cancelled, "a.txt: transfer cancelled.")), send.after("rejected", "cancelled"))

    @Test
    fun `Other errors wait for the user`() {
        for (code in listOf("integrity", "io", "anything new")) assertEquals(send.stopped("why"), held(send.after(code)), code)
        assertEquals(receive.stopped("why"), held(receive.after("rejected", "destination_exists")))
    }

    @Test
    fun `Offer becomes a transfer with the same ID`() {
        val offer = IncomingOffer("id", TransferJob.BUNDLE_NAME, 1, "x", "Mac", TransferRoute.Known, "{}")
        val job = TransferJob.receive(offer, "s", "p", Instant.EPOCH)
        assertEquals(listOf("id", "x", "Mac", TransferRoute.Known, "{}", "Clipboard"), listOf(job.id, job.peerId, job.peerName, job.route, job.offer, job.title))
        assertEquals(TransferDirection.Receive, job.direction)
    }

    @Test
    fun `Only a recent transfer continues after a restart`() {
        assertEquals(send, send.restored(Instant.EPOCH.plusSeconds(3599)))
        val old = send.restored(Instant.EPOCH.plusSeconds(3600))
        assertEquals("Interrupted when SendCopy was closed.", old.problem)
        val again = old.retried(Instant.EPOCH.plusSeconds(9000))
        assertEquals(again, again.restored(Instant.EPOCH.plusSeconds(9001)))
        assertEquals("why", send.stopped("why").restored(Instant.MAX).problem)
    }

    @Test
    fun `Discarded transfer ends as cancelled, failed or saved`() {
        assertEquals(TransferEnd(TransferResult.Cancelled), send.discarded())
        assertEquals(TransferEnd(TransferResult.Failed, note = "No answer from Peer."), held(send.after("delivery_unknown")).discarded())
        val saved = receive.copy(isSaved = true).stopped("why").discarded()
        assertEquals(TransferResult.Done to "Peer may not know that it arrived.", saved.result to saved.note)
    }

    @Test
    fun `Only the newest transfers are kept`() {
        fun past(number: Int) = PastTransfer(job("$number", TransferDirection.Send, "x"), TransferEnd(TransferResult.Done), Instant.ofEpochSecond(number.toLong()))
        val list = (1..60).fold(emptyList<PastTransfer>()) { list, number -> list.adding(listOf(past(number))) }
        assertEquals((60 downTo 11).map { "$it" }, list.map { it.id })
        assertEquals(50, list.adding(listOf(past(60))).size)
    }

    @Test
    fun `Claimed code becomes a transfer`() {
        assertEquals("123456", OneTimeShare.normalizeCode(" 123-456 7"))
        assertEquals("12", OneTimeShare.normalizeCode("12a٣"))
        val job = OneTimeShare("123456", Instant.EPOCH, "Clipboard", "s", "p", TransferJob.BUNDLE_NAME).claimedBy("x", "Mac", Instant.EPOCH)
        assertEquals(listOf(TransferRoute.OneTime, "123456", "x", true), listOf(job.route, job.oneTimeCode, job.peerId, job.isBundle))
        UUID.fromString(job.id)
    }
}
