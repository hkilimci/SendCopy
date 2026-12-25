package com.sendcopy.domain

import java.nio.ByteBuffer
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Names, addresses, images and shared content that come from outside the app. */
class UntrustedInputTest {
    @Test
    fun `Name from another device is safe`() {
        val names = mapOf(
            "report.pdf" to "report.pdf",
            "../../a.txt" to "a.txt",
            """..\..\a.apk""" to "a.apk",
            "/data/data/com.sendcopy/a.db" to "a.db",
            ".." to "Received file",
            "" to "Received file",
            "folder/" to "Received file",
            ".nomedia" to "_.nomedia",
            ".gitignore" to "_.gitignore",
            " .hidden" to "_.hidden",
            "a:b?.txt" to "a_b_.txt",
            "a.apk. . " to "a.apk",
            // Normal names here, although Windows reserves them.
            "con.txt" to "con.txt",
            "invoice\u202Efdp.apk" to "invoicefdp.apk",
            "a\nb\u0000.txt" to "ab.txt",
            "aile 👨‍👩‍👧.jpg" to "aile 👨‍👩‍👧.jpg",
        )
        for ((name, expected) in names) assertEquals(expected, ReceivedFile.safeName(name), name)
    }

    @Test
    fun `Long name keeps its extension and fits in bytes`() {
        fun size(name: String) = name.encodeToByteArray().size
        val emoji = ReceivedFile.safeName("😀".repeat(200) + ".jpeg")
        assertTrue(size(emoji) in 236..240 && emoji.endsWith("😀.jpeg"), emoji)
        assertEquals("ğ".repeat(118) + ".pdf", ReceivedFile.safeName("ğ".repeat(200) + ".pdf"))
        assertEquals(240, size(ReceivedFile.safeName("a".repeat(300))))
        assertEquals(240, size(ReceivedFile.safeName("a." + "b".repeat(300))))
        assertEquals(240, size(ReceivedFile.safeName("." + "b".repeat(300))))
    }

    @Test
    fun `Each relay has one spelling`() {
        for (same in listOf("https://relay.example.com", " HTTPS://Relay.Example.com:443/ ", "https://relay.example.com/?a=b#c"))
            assertEquals("https://relay.example.com", RelayAddress.normalize(same), same)
        assertEquals("wss://relay.example.com:8443/a", RelayAddress.normalize("wss://relay.example.com:8443/a/"))
    }

    @Test
    fun `The relay of SendCopy keeps its saved name at its new address`() {
        for (same in listOf("https://sendcopy-production.up.railway.app", "https://relay.sendcopy.cc/")) assertEquals(RelayAddress.SENDCOPY, RelayAddress.normalize(same))
        assertEquals("https://relay.sendcopy.cc", RelayAddress.toConnect(RelayAddress.SENDCOPY))
        assertEquals("https://relay.example.com", RelayAddress.toConnect("https://relay.example.com"))
    }

    @Test
    fun `Only this phone is reached without TLS`() {
        for (local in listOf("http://localhost:3000", "ws://127.0.0.1:3000", "http://[::1]:3000")) assertEquals(local, RelayAddress.normalize(local))
        for (refused in listOf(
            "http://relay.example.com", "http://192.168.1.2:3000", "http://127.evil.com", "http://127.0.0.1.evil.com", "http://localhost.evil.com",
            "ftp://localhost", "https://user:secret@relay.example.com", "https://relay.example.com:70000", "relay.example.com", "https://", "", "not an address",
        )) assertNull(RelayAddress.normalize(refused), refused)
    }

    @Test
    fun `Image that declares a huge size is refused`() {
        fun png(width: Int, height: Int) =
            ByteBuffer.allocate(24).putLong(0x89504E470D0A1A0AuL.toLong()).putInt(13).putInt(0x49484452).putInt(width).putInt(height).array()
        assertTrue(PngImage.isSafe(png(4000, 4000)))
        for ((width, height) in listOf(0 to 1, 1 to 8193, 4001 to 4000, -1 to 1, -1 to -1)) assertFalse(PngImage.isSafe(png(width, height)), "$width x $height")
        assertFalse(PngImage.isSafe(png(1, 1).copyOf(23)))
        assertFalse(PngImage.isSafe(png(1, 1).also { it[0] = 0 }))
    }

    @Test
    fun `Shared text keeps its formatting`() {
        val entry = assertNotNull(SharedContent("a", "<b>a</b>").textEntry("This phone", Instant.EPOCH))
        assertEquals(ClipKind.RichText, entry.kind)
        assertEquals(ClipKind.Text, SharedContent("a", " ").textEntry("", Instant.EPOCH)?.kind)
        assertNull(SharedContent(" \n").textEntry("", Instant.EPOCH))
        assertEquals(listOf(true, false), listOf(true, false).map { SharedContent("a", isSensitive = it).textEntry("", Instant.EPOCH)?.isSensitive })
    }

    @Test
    fun `Shared images enter the history and other files do not`() {
        fun file(type: String?) = SharedFile("content://1", "a", type, null)
        assertTrue(file("image/jpeg").belongsInHistory)
        assertFalse(file("application/pdf").belongsInHistory)
        assertFalse(file(null).belongsInHistory)
        assertTrue(SharedContent(" ").isEmpty)
        assertFalse(SharedContent(files = listOf(file(null))).isEmpty)

        val items = SharedContent("a", files = listOf(file(null), file("image/png"))).outgoing("", Instant.EPOCH)
        assertEquals(listOf(true, true, false), items.map { it is Outgoing.File })
        assertEquals(2, ClipEntry.files(listOf(StoredFile("1", "a"), StoredFile("2", "b")), "", Instant.EPOCH).outgoing().size)
    }

    @Test
    fun `Files that the relay refuses are found before sending`() {
        assertNotNull(SharedFile.problem(0, Long.MAX_VALUE))
        assertNull(SharedFile.problem(1, Long.MAX_VALUE))
        val large = 3 * SharedFile.RESERVE
        assertNull(SharedFile.problem(large, large + SharedFile.RESERVE))
        assertNotNull(SharedFile.problem(large + 1, large + SharedFile.RESERVE))
        // A nearly full phone can still send a small file.
        assertNull(SharedFile.problem(5_000, 10_000))
        assertNotNull(SharedFile.problem(5_001, 10_000))
    }
}
