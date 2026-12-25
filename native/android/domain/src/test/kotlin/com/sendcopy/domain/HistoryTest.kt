package com.sendcopy.domain

import java.time.Instant
import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

class HistoryTest {
    private val now = Instant.parse("2026-12-23T09:00:00Z")
    private fun clip(text: String, origin: String = "This phone") = ClipEntry.content(listOf(ClipPart.text(text)), origin, now)
    private fun block(letter: Char, bytes: Long) = clip(letter.toString().repeat(bytes.toInt()))
    /** The first text is the newest one. */
    private fun history(vararg texts: String) = texts.reversed().fold(ClipHistory.Empty) { h, t -> h.insert(clip(t)) }
    private val List<ClipEntry>.titles get() = map { it.title }
    private fun ClipHistory.id(title: String) = entries.first { it.title == title }.id

    @Test
    fun `Kind follows the richest format`() {
        val text = ClipPart.text("a")
        val html = ClipPart(ClipFormat.Html, byteArrayOf(1))
        val png = ClipPart(ClipFormat.Png, byteArrayOf(1))
        assertEquals(ClipKind.Text, clip("a").kind)
        assertEquals(ClipKind.RichText, ClipEntry.content(listOf(text, html), "", now).kind)
        assertEquals(ClipKind.Image, ClipEntry.content(listOf(text, html, png), "", now).kind)
        assertEquals("Clipboard image", ClipEntry.content(listOf(png), "", now).title)
        assertNull(ClipEntry.content(listOf(png), "", now).plainText(now))
        assertEquals(listOf(text), ClipEntry.content(listOf(text, html), "", now).plainText(now)?.parts)
        val files = ClipEntry.files(listOf(StoredFile("content://1", "a.txt"), StoredFile("content://2", "b.txt")), "", now)
        assertEquals(ClipKind.File to "a.txt, b.txt", files.kind to files.title)
    }

    @Test
    fun `Entry holds content or files`() {
        val text = ClipPart.text("a")
        assertFailsWith<IllegalArgumentException> { ClipEntry.content(emptyList(), "", now) }
        assertFailsWith<IllegalArgumentException> { ClipEntry(UUID.randomUUID(), now, "", listOf(text), listOf(StoredFile("u", "b"))) }
        assertFailsWith<IllegalArgumentException> { ClipEntry.content(listOf(text, ClipPart.text("b")), "", now) }
    }

    @Test
    fun `Long text is never cut inside a character`() {
        assertEquals("ğ".repeat(180), clip("\n  " + "ğ".repeat(9000)).title)
        // The 4096-byte preview ends inside a three-byte character.
        assertTrue(history("€".repeat(3000)).view(search = "\uFFFD").isEmpty())
        assertFalse(clip("a" + "😀".repeat(200)).title.last().isHighSurrogate())
    }

    @Test
    fun `Adding again moves the item to the top`() =
        assertEquals(listOf("b", "a"), history("a", "b").insert(clip("b")).entries.titles)

    @Test
    fun `Pinned items stay on top in the order of pinning`() {
        var history = history("a", "b", "c")
        history = history.pin(history.id("c")).pin(history.id("b")).insert(clip("new"))
        assertEquals(listOf("c", "b", "new", "a"), history.view().titles)

        // The same content again keeps its pin and its place.
        val old = history.id("c")
        history = history.insert(clip("c"))
        assertNotEquals(old, history.id("c"))
        assertEquals(listOf("c", "b", "new", "a"), history.view().titles)
        assertEquals(listOf("b", "c", "new", "a"), history.unpin(history.id("c")).view().titles)
    }

    @Test
    fun `Limits apply to unpinned items only`() {
        var history = history("pinned")
        history = history.pin(history.id("pinned"))
        repeat(600) { history = history.insert(clip("$it")) }
        assertEquals(ClipHistory.MAX_ENTRIES + 1, history.entries.size)
        assertTrue("pinned" in history.entries.titles)

        val quarters = ('a'..'e').fold(ClipHistory.Empty) { h, c -> h.insert(block(c, ClipHistory.MAX_BYTES / 4)) }
        assertEquals(4, quarters.entries.size)
        assertSame(quarters, quarters.insert(block('x', ClipHistory.MAX_BYTES + 1)))
    }

    @Test
    fun `Pins have a limit of their own`() {
        var history = history(*Array(10) { "$it" })
        for (entry in history.entries) history = history.pin(entry.id)
        assertEquals(ClipHistory.MAX_PINS, history.pins.size)
        assertSame(history, history.pin(history.id("9")))
        assertSame(history, history.pin(history.id("0")))
        assertSame(history, history.pin(UUID.randomUUID()))

        // Large pins must not fill the memory of the phone.
        var large = ('a'..'c').fold(ClipHistory.Empty) { h, c -> h.insert(block(c, ClipHistory.MAX_BYTES / 3)) }
        for (entry in large.entries) large = large.pin(entry.id)
        large = large.insert(block('d', ClipHistory.MAX_BYTES / 3))
        assertEquals(3, large.pins.size)
        assertSame(large, large.pin(large.entries[0].id))
    }

    @Test
    fun `Clearing and ageing keep pinned items`() {
        var history = history("a", "b")
        history = history.pin(history.id("b"))
        assertSame(history, history.removeOlderThan(now))
        assertEquals(listOf("b"), history.removeOlderThan(now.plusSeconds(1)).entries.titles)
        assertEquals(listOf("b"), history.clear().entries.titles)
        assertTrue(history.remove(history.id("b")).pins.isEmpty())
    }

    @Test
    fun `Restoring drops invalid pins`() {
        val entry = clip("a")
        assertEquals(listOf(entry.id), ClipHistory.restore(listOf(entry), listOf(UUID.randomUUID(), entry.id, entry.id)).pins)
    }

    @Test
    fun `Search ignores case, also in Turkish`() {
        for ((text, search) in listOf("ISPARTA" to "ısparta", "İstanbul" to "istanbul", "istanbul" to "İST", "FILE" to "file", "file" to "FILE", "Ağrı" to "AĞRI "))
            assertEquals(1, history(text).view(search = search).size, "$text / $search")
    }

    @Test
    fun `Search finds the text in a picture`() {
        fun picture(byte: Byte) = ClipEntry.content(listOf(ClipPart(ClipFormat.Png, byteArrayOf(byte))), "Mac", now)
        val (invoice, other) = picture(1) to picture(2)
        var history = ClipHistory.Empty.insert(clip("a")).insert(other).insert(invoice)
        assertEquals(listOf(true, true, false), history.entries.map { it.needsReading })
        history = history.setPictureText(invoice.id, "FATURA\nİade günü").setPictureText(other.id, "")
        assertTrue(history.entries.none { it.needsReading })
        assertEquals(listOf(invoice.id), history.view(search = "iade").map { it.id })
        assertEquals("Clipboard image", history.view(search = "fatura").single().title)
        assertSame(history, history.setPictureText(UUID.randomUUID(), "gone"))

        // The same picture is not read again.
        val copy = picture(1)
        assertEquals(listOf(copy.id), history.insert(copy).view(search = "fatura").map { it.id })
        assertEquals(ClipEntry.MAX_PICTURE_TEXT, invoice.withPictureText("a".repeat(20_000)).pictureText?.length)
    }

    @Test
    fun `Parts cover a large picture`() {
        assertEquals(listOf(0), PictureParts.starts(1280))
        assertEquals(listOf(0, 10), PictureParts.starts(1290))
        assertEquals(listOf(0, 1120, 2240), PictureParts.starts(3520))
        for (length in 1281..9000) {
            val starts = PictureParts.starts(length)
            assertEquals(length - PictureParts.SIDE, starts.last())
            assertTrue(starts.zipWithNext().all { (a, b) -> b - a in 1..1120 })
        }
        assertEquals("a\nb\nc", PictureParts.join(listOf("a\nb", "", "b\nc")))
    }

    @Test
    fun `Search covers origin and kind`() {
        val history = history("a").insert(clip("b", "iPhone"))
        assertEquals(listOf("b"), history.view(search = "iphone").titles)
        assertTrue(history.view(ClipKind.Image).isEmpty())
        assertEquals(2, history.view(ClipKind.Text).size)
    }
}
