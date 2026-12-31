package com.sendcopy.domain

import java.time.Duration
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class VerificationCodesTest {
    private val now = Instant.parse("2026-12-31T09:00:00Z")
    private fun after(seconds: Long) = now + Duration.ofSeconds(seconds)

    private fun notice(app: String = "sms", isOngoing: Boolean = false, isGroupSummary: Boolean = false) =
        PhoneNotice("1", app, isOngoing, isGroupSummary) { error("Nobody may read it yet.") }

    private fun order(code: String, key: String = "1", receivers: Set<String> = setOf("mac"), start: Long = 0) = CodeOrder(key, code, "Bank", "Messages", receivers, after(start))
    private fun List<CodeOrder>.sent(time: Long, vararg online: String = arrayOf("mac")) = next(online.toSet(), after(time)).map { it.first.code to it.second }

    @Test
    fun `Only messages of the chosen apps count`() {
        val apps = setOf("sms")
        assertTrue(notice().counts(apps))
        assertFalse(notice("chat").counts(apps))
        assertFalse(notice(isOngoing = true).counts(apps))
        assertFalse(notice(isGroupSummary = true).counts(apps))
        assertFalse(notice().counts(emptySet()))
    }

    @Test
    fun `Code comes from the text and never from the title`() {
        val content = NoticeContent("5554321", "short", "short and long", listOf("old line", " ", "short", "new line"))
        assertEquals(listOf("short", "short and long", "new line", "old line") to "5554321", content.texts to content.source)
    }

    @Test
    fun `Newest message of a conversation tells the code and its sender`() {
        fun content(vararg messages: NoticeMessage) = NoticeContent("Private project", "old", lines = listOf("old"), messages = messages.toList())
        // The earlier messages of the bank hold old codes, and the title can be anything.
        assertEquals(listOf("new") to "Alice", content(NoticeMessage("old", "Bob"), NoticeMessage("new", "Alice")).let { it.texts to it.source })
        assertEquals("", content(NoticeMessage("new", null)).source)
        assertEquals(emptyList(), content(NoticeMessage("old", "Bob"), NoticeMessage("", "Alice")).texts)
    }

    @Test
    fun `Same notification gives a code only once`() {
        val seen = SeenCodes()
        assertEquals("1111", seen.newest("1", listOf("1111")))
        assertEquals(null, seen.newest("1", listOf("1111")))
        // The app added a line below the old one.
        assertEquals("2222", seen.newest("1", listOf("1111", "2222")))
        assertEquals(null, seen.newest("1", listOf("1111", "2222")))
        assertEquals("1111", seen.newest("2", listOf("1111")))
        // The older code is not sent when the app shows the same again.
        assertEquals("4444", seen.newest("3", listOf("4444", "3333")))
        assertEquals(null, seen.newest("3", listOf("4444", "3333")))
        for (i in 1..50) seen.newest("$i", listOf("5555"))
        assertEquals("1111", seen.newest("2", listOf("1111")), "Only the newest ones are in the memory.")
    }

    @Test
    fun `Each computer is tried for one minute`() {
        val order = order("1111", receivers = setOf("mac", "pc"))
        val orders = listOf(order)
        assertEquals(emptyList(), orders.sent(0, "other"))
        assertEquals(listOf("1111" to "mac"), orders.sent(0, "mac", "other"))
        assertEquals(emptyList(), orders.sent(0), "It is on its way.")
        order.answered("mac", gotNothing = false, after(1))
        assertEquals(listOf("1111" to "pc"), orders.sent(1, "mac", "pc"))
        order.answered("pc", gotNothing = true, after(2))
        assertEquals(emptyList(), orders.sent(4, "pc"))
        assertEquals(listOf("1111" to "pc"), orders.sent(5, "pc"))
        assertFalse(order.isOver(after(60)), "The computer can still answer.")
        order.answered("pc", gotNothing = true, after(61))
        assertEquals(listOf(true, true), listOf(order.isOver(after(61)), order.isLost))
        assertEquals(emptyList(), orders.sent(65, "pc"))
    }

    @Test
    fun `Order is over when every computer has answered`() {
        val order = order("1111")
        assertFalse(order.isOver(now))
        listOf(order).sent(0)
        assertFalse(order.isOver(now))
        order.answered("mac", gotNothing = false, after(1))
        assertEquals(listOf(true, false), listOf(order.isOver(after(1)), order.isLost))
    }

    @Test
    fun `Computer that the user no longer wants gets nothing`() {
        val order = order("1111", receivers = setOf("mac", "pc"))
        listOf(order).sent(0, "pc")
        order.keep(setOf("other"))
        assertEquals(emptyList(), listOf(order).sent(0, "mac", "pc"))
        // What is on its way still gets its answer, but no second attempt.
        assertFalse(order.isOver(now))
        order.answered("pc", gotNothing = true, after(1))
        assertEquals(listOf(true, false), listOf(order.isOver(after(1)), order.isLost))
    }

    @Test
    fun `Older code never arrives after a newer one`() {
        val old = order("1111")
        var orders = listOf(old)
        orders.sent(0)
        old.answered("mac", gotNothing = true, after(0))
        orders = orders.adding(order("2222", key = "2", start = 1))
        assertEquals(emptyList(), orders.sent(1), "The first one waits for its next attempt.")
        assertEquals(listOf("1111" to "mac"), orders.sent(3))
        assertEquals(emptyList(), orders.sent(4))
        old.answered("mac", gotNothing = false, after(4))
        assertEquals(listOf("2222" to "mac"), orders.sent(4))
    }

    @Test
    fun `Refusal belongs to the codes that wait then`() {
        val old = order("1111").apply { isRefused = true }
        val next = order("2222", key = "2")
        listOf(old).adding(next)
        assertTrue(next.isRefused, "Nobody starts the service again for it.")
        assertFalse(order("3333", key = "3").also { emptyList<CodeOrder>().adding(it) }.isRefused)
    }

    @Test
    fun `Newer code of the same notification replaces the old one`() {
        val old = order("1111")
        val orders = listOf(old).also { it.sent(0) }.also { old.answered("mac", gotNothing = true, after(0)) }.adding(order("2222", start = 1))
        assertEquals(listOf("2222" to "mac"), orders.sent(1))
        assertTrue(old.isOver(after(1)))
    }
}
