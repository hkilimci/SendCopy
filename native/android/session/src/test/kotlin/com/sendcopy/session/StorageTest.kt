package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipHistory
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.StoredFile
import com.sendcopy.domain.TransferDirection
import com.sendcopy.domain.TransferJob
import com.sendcopy.domain.TransferRoute
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException
import java.time.Instant
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class StorageTest {
    private val folder = TempFolder()
    private val secrets = MemorySecrets()
    private fun open() = Vault.open(folder.root, secrets)
    private fun entryFiles() = folder["entries"].listFiles().orEmpty()

    @AfterTest
    fun clean() = folder.close()

    @Test
    fun `Files are encrypted and bound to their name`() {
        val secret = "private clipboard ✓"
        open().save("a", secret.encodeToByteArray())
        assertEquals(secret, open().load("a")?.decodeToString())
        assertNull(open().load("missing"))
        assertFalse(folder["a.enc"].holds(secret))

        folder["a.enc"].copyTo(folder["b.enc"])
        assertFailsWith<GeneralSecurityException> { open().load("b") }
        folder["a.enc"].writeBytes(folder["a.enc"].readBytes().also { it[it.size - 1] = (it.last() + 1).toByte() })
        assertFailsWith<GeneralSecurityException> { open().load("a") }
    }

    @Test
    fun `Missing key never replaces existing data`() {
        open().save("a", byteArrayOf(1))
        secrets.values.clear()
        assertFailsWith<IOException> { open() }
        assertTrue(secrets.values.isEmpty())
    }

    @Test
    fun `Identity is created once`() {
        val seed = ByteArray(32) { it.toByte() }
        val identity = DeviceIdentity.loadOrCreate(secrets) { seed }
        val again = DeviceIdentity.loadOrCreate(secrets) { error("A second identity") }
        assertEquals(identity.id, again.id)
        assertContentEquals(seed, again.seed)
    }

    @Test
    fun `Damaged identity is reported without its content`() {
        for (damaged in listOf("""{"id":"x","seed":[1]}""", """{"id":"private-id","seed":""", "")) {
            secrets.write("identity", damaged.encodeToByteArray())
            val error = assertFailsWith<IOException> { DeviceIdentity.loadOrCreate(secrets) { ByteArray(32) } }
            assertEquals("The saved identity is not valid.", error.message)
            assertNull(error.cause)
        }
    }

    @Test
    fun `Only work folders are deleted`() {
        val vault = open()
        val own = folder["a.txt"].apply { writeText("not a work folder") }
        vault.removeWorkFolder(own.path)
        assertTrue(own.exists())

        val used = vault.createWorkFolder(TransferJob.newId())
        val unused = vault.createWorkFolder(TransferJob.newId())
        vault.removeUnusedWorkFolders(listOf(File(used, "x").path, own.path))
        assertEquals(true to false, used.exists() to unused.exists())
        vault.removeWorkFolder(File(used, "x").path)
        assertFalse(used.exists())
        for (id in listOf("../x", "", "..")) assertFailsWith<IOException> { vault.createWorkFolder(id) }
    }

    @Test
    fun `History returns with order, content and pins`() {
        val now = Instant.parse("2026-12-23T09:00:00.123456789Z")
        val rich = ClipEntry.content(
            listOf(ClipPart.text("a"), ClipPart(ClipFormat.Html, "<b>a</b>".encodeToByteArray()), ClipPart(ClipFormat.Png, byteArrayOf(1, 2)), ClipPart(ClipFormat.Rtf, byteArrayOf(3))),
            "Mac ✓", now,
        )
        val history = ClipHistory.Empty.insert(clip("old")).insert(rich).insert(ClipEntry.files(listOf(StoredFile("content://1", "ğ.pdf")), "PC", now)).pin(rich.id)
        HistoryStore(open()).save(history)

        val loaded = HistoryStore(open()).load()
        assertEquals(history.entries.map { listOf(it.id, it.created, it.origin, it.title) }, loaded.entries.map { listOf(it.id, it.created, it.origin, it.title) })
        assertTrue(history.entries.zip(loaded.entries).all { (a, b) -> a.hasSameContent(b) })
        assertEquals(listOf(rich.id), loaded.pins)
        assertTrue(entryFiles().none { it.holds("<b>") })
    }

    @Test
    fun `Text of a picture returns without a new copy of the picture`() {
        val picture = ClipEntry.content(listOf(ClipPart(ClipFormat.Png, byteArrayOf(1, 2))), "Mac", Instant.EPOCH)
        val history = ClipHistory.Empty.insert(picture)
        val store = HistoryStore(open())
        store.save(history)
        // A version without this feature saved such an index.
        open().save("index", """{"ids":["${picture.id}"],"pins":[]}""".encodeToByteArray())
        assertEquals(listOf(null), HistoryStore(open()).load().entries.map { it.pictureText })

        val written = entryFiles().single().readBytes()
        store.save(history.setPictureText(picture.id, "Fatura"))
        assertEquals(listOf("Fatura"), HistoryStore(open()).load().entries.map { it.pictureText })
        assertTrue(written.contentEquals(entryFiles().single().readBytes()))
        // It is as private as the picture.
        assertTrue(folder.root.walk().filter { it.isFile }.none { it.holds("Fatura") })
    }

    @Test
    fun `Private content stays marked`() {
        val secret = ClipEntry.content(listOf(ClipPart.text("a")), "Phone", Instant.EPOCH, isSensitive = true)
        HistoryStore(open()).save(ClipHistory.Empty.insert(clip("b")).insert(secret))
        val loaded = HistoryStore(open()).load().entries
        assertEquals(listOf(true, false), loaded.map { it.isSensitive })
        assertEquals(true, loaded[0].plainText(Instant.EPOCH)?.isSensitive)
    }

    @Test
    fun `Deleted and orphaned entries leave the disk`() {
        val history = ClipHistory.Empty.insert(clip("a")).insert(clip("b"))
        HistoryStore(open()).apply {
            save(history)
            save(history.remove(history.entries[0].id))
        }
        assertEquals(1, entryFiles().size)
        open().save("entries/orphan", byteArrayOf(1))
        assertEquals(listOf("a"), HistoryStore(open()).load().entries.map { it.title })
        assertEquals(1, entryFiles().size)
    }

    @Test
    fun `Unreadable entry stays until the user clears the history`() {
        HistoryStore(open()).save(ClipHistory.Empty.insert(clip("a")).insert(clip("b")))
        entryFiles()[0].writeText("damaged")
        val store = HistoryStore(open())
        store.save(store.load().insert(clip("c")))
        assertEquals(1 to 3, store.unreadableCount to entryFiles().size)
        store.forgetUnreadable()
        store.save(ClipHistory.Empty)
        assertEquals(0, entryFiles().size)
    }

    @Test
    fun `Transfers return with every field`() {
        val job = TransferJob(
            "1", "s", TransferDirection.Receive, "p", "n", "x", "X", Instant.parse("2026-12-23T09:00:00Z"),
            TransferRoute.OneTime, "123456", "{}", StoredFile("content://1", "n"), isSaved = true, problem = "why",
        )
        open().saveJson("transfers", listOf(job))
        assertEquals(listOf(job), open().loadJson<List<TransferJob>>("transfers"))
    }
}
