package com.sendcopy.domain

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PairingWordsTest {
    private fun words(vararg words: String) = PairingWords(words.toList())

    @Test
    fun `Each word gets its own box`() {
        val first = PairingWords().typed("Riv", 0)
        assertEquals(words("riv", "", "", "") to null, first.words to first.next)
        val second = first.words.typed("River ", 0)
        assertEquals(words("river", "", "", "") to 1, second.words to second.next)
        val third = second.words.typed("stone-c", 1)
        assertEquals(words("river", "stone", "c", "") to 2, third.words to third.next)
        assertFalse(third.words.isComplete)
        assertEquals(words("river", "", "c", "") to null, third.words.typed("", 1).let { it.words to it.next })
    }

    @Test
    fun `Pasted code fills all boxes`() {
        val pasted = words("x", "", "", "").typed(" Cloud-lamp-river-stone\n", 2)
        assertEquals("cloud-lamp-river-stone" to 3, pasted.words.code to pasted.next)
        assertTrue(pasted.words.isComplete)
        assertEquals(words("a", "b", "c", "d"), words("a", "b", "c", "").typed("d e f", 3).words)
        assertEquals(words("a", "", "", ""), words("a", "b", "", "").typed(" ", 1).words)
    }

    @Test
    fun `Only a complete code is taken from a picture`() {
        assertEquals("river-stone-cloud-lamp", PairingWords.parse(" River-stone-cloud-lamp ")?.code)
        for (other in listOf("", "river-stone-cloud", "a-b-c-d-e", "https://example.com/a-b-c-d", "a-b-c-1")) assertNull(PairingWords.parse(other), other)
    }
}
