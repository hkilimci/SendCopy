package com.sendcopy.domain

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class GroupTextTest {
    private val text = GroupText()

    @Test
    fun `Text goes to the group once`() {
        assertEquals("a", text.next("a"))
        assertNull(text.next("a"))
        assertEquals("b", text.next("b"))
        assertEquals("a", text.next("a"))
        assertNull(text.next(" "))
        assertNull(text.next(null))
    }

    @Test
    fun `Text that did not arrive can be copied again`() {
        text.next("a")
        text.failed("a")
        assertEquals("a", text.next("a"))
        assertEquals("b", text.next("b"))
        text.failed("a")
        assertNull(text.next("b"))
    }

    @Test
    fun `Text of the group does not go back`() {
        text.received("a")
        assertNull(text.next("a"))
        assertEquals("b", text.next("b"))
    }

    @Test
    fun `Text that does not fit into a message stays here`() {
        assertNull(text.next("x".repeat(400_001)))
        assertNull(text.next("\n".repeat(100_000)))
        assertEquals(400_000, text.next("x".repeat(400_000))?.length)
    }
}
