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

    @Test
    fun `Only messages of the chosen apps count`() {
        val apps = setOf("sms")
        assertTrue(PhoneNotice("1", "sms").counts(apps))
        assertFalse(PhoneNotice("1", "chat").counts(apps))
        assertFalse(PhoneNotice("1", "sms", isOngoing = true).counts(apps))
        assertFalse(PhoneNotice("1", "sms", isGroupSummary = true).counts(apps))
        assertFalse(PhoneNotice("1", "sms").counts(emptySet()))
    }

    @Test
    fun `Code comes from the text and never from the title`() {
        val notice = PhoneNotice("1", "sms", title = "5554321", text = "short", longText = "short and long", lines = listOf("short", " ", "line"))
        assertEquals(listOf("short", "short and long", "line"), notice.texts)
        // The earlier messages of the bank hold old codes.
        assertEquals(listOf("new"), PhoneNotice("1", "sms", "Bank", text = "old", lines = listOf("old"), messages = listOf("old", "new")).texts)
        assertEquals(emptyList(), PhoneNotice("1", "sms", "Bank", messages = listOf("old", "")).texts)
    }

    @Test
    fun `Same notification gives a code only once`() {
        val seen = SeenCodes()
        assertTrue(seen.isNew("1", "1111"))
        assertFalse(seen.isNew("1", "1111"))
        assertTrue(seen.isNew("1", "2222"))
        assertFalse(seen.isNew("1", "1111"))
        assertTrue(seen.isNew("2", "1111"))
        for (i in 1..50) seen.isNew("$i", "3333")
        assertTrue(seen.isNew("2", "1111"), "Only the newest ones are in the memory.")
    }

    @Test
    fun `Each computer is tried for one minute`() {
        val order = CodeOrder("1111", "Bank", "Messages", setOf("mac", "pc"), now)
        assertEquals(emptyList(), order.next(emptySet(), now))
        assertEquals(listOf("mac"), order.next(setOf("mac", "other"), now))
        assertEquals(emptyList(), order.next(setOf("mac"), now), "It is on its way.")
        order.answered("mac", gotNothing = false, after(1))
        assertEquals(listOf("pc"), order.next(setOf("mac", "pc"), after(1)))
        order.answered("pc", gotNothing = true, after(2))
        assertEquals(emptyList(), order.next(setOf("pc"), after(4)))
        assertEquals(listOf("pc"), order.next(setOf("pc"), after(5)))
        assertFalse(order.isOver(after(60)), "The computer can still answer.")
        order.answered("pc", gotNothing = true, after(61))
        assertTrue(order.isOver(after(61)))
        assertEquals(emptyList(), order.next(setOf("pc"), after(65)))
    }

    @Test
    fun `Order is over when every computer has answered`() {
        val order = CodeOrder("1111", "Bank", "Messages", setOf("mac"), now)
        assertFalse(order.isOver(now))
        order.next(setOf("mac"), now)
        assertFalse(order.isOver(now))
        order.answered("mac", gotNothing = false, after(1))
        assertTrue(order.isOver(after(1)))
    }
}
