package com.sendcopy.platform

import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.PngImage
import com.sendcopy.domain.SharedContent
import com.sendcopy.session.SessionException
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.time.Instant
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Files, the clipboard and the share menu with the real Android. */
class SharedContentTest {
    private val storage = SharedStorage(context)
    private val clipboard = PhoneClipboard(context, storage)
    private val menu = ShareMenu(context)
    private val source = File(context.cacheDir, "content").apply { writeText("abc") }
    private val created = mutableListOf<Uri>()
    private val prefix = "t${System.nanoTime()}"

    @AfterTest
    fun clean() = created.forEach { context.contentResolver.delete(it, null, null) }

    private fun publish(name: String) = storage.publish(source, name).also { created += Uri.parse(it.uri) }
    private fun shared(name: String, type: String, content: ByteArray) = sharedFile(name, type, content).also { created += it }
    private fun image(width: Int, height: Int, format: Bitmap.CompressFormat) =
        ByteArrayOutputStream().also { Bitmap.createBitmap(width, height, Bitmap.Config.RGB_565).compress(format, 90, it) }.toByteArray()
    private fun content(vararg parts: ClipPart) = ClipEntry.content(parts.toList(), "Mac", Instant.now())
    private fun part(format: ClipFormat, text: String) = ClipPart(format, text.encodeToByteArray())

    @Test
    fun receivedFilesKeepTheirNamesAndNeverReplaceEachOther() {
        for (name in listOf("$prefix.pdf", "$prefix.apk", "$prefix.unknown", prefix, "$prefix.tar.gz", "$prefix.JPG", "$prefix ğü €.txt")) {
            val stored = publish(name)
            assertEquals(name, stored.name)
            assertContentEquals("abc".encodeToByteArray(), read(Uri.parse(stored.uri)))
        }
        // More than Android numbers by itself.
        val names = (1..40).map { publish("$prefix-same.txt").name }
        assertEquals(40, names.toSet().size)
        assertTrue(names.all { it.endsWith(".txt") }, names.toString())
        assertFailsWith<IOException> { storage.publish(File(context.cacheDir, "missing"), "$prefix-missing.txt") }
    }

    @Test
    fun imagesBecomePngWithinTheLimits() {
        val png = storage.toPng(shared("$prefix.jpg", "image/jpeg", image(60, 40, Bitmap.CompressFormat.JPEG)).toString())
        assertTrue(PngImage.isSafe(assertNotNull(png)))
        assertNull(storage.toPng(shared("$prefix-wide.png", "image/png", image(PngImage.MAX_SIDE + 1, 1, Bitmap.CompressFormat.PNG)).toString()))
        assertNull(storage.toPng(shared("$prefix-no.png", "image/png", "no image".encodeToByteArray()).toString()))
        assertNull(storage.toPng("content://other.app.broken/1"))
        assertFailsWith<IOException> { storage.open("content://other.app.broken/1") }
    }

    @Test
    fun sharedAddressesCannotPointIntoSendCopy() {
        for (address in listOf(
            "content://${context.packageName}.copied/copied/a.txt", "content://0@${context.packageName}.copied/copied/a.txt",
            "file://${context.filesDir}/a", "/data/local/a", "content:/a",
        )) {
            assertNull(storage.describe(Uri.parse(address)), address)
            assertFailsWith<IOException>(address) { storage.open(address) }
            assertNull(storage.toPng(address), address)
        }
    }

    @Test
    fun shareMenuGivesTextAndFiles() = onMain {
        assertNull(menu.read(Intent(Intent.ACTION_MAIN)))
        val text = Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_TEXT, "look").putExtra(Intent.EXTRA_HTML_TEXT, "<b>look</b>")
        assertEquals(SharedContent("look", "<b>look</b>"), menu.read(text))
        assertEquals(SharedContent(), menu.read(Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, "no address")))

        val file = shared("$prefix.pdf", "application/pdf", ByteArray(5))
        val broken = Uri.parse("content://other.app.broken/1")
        val own = Uri.parse("content://${context.packageName}.copied/copied/a.txt")
        val several = Intent(Intent.ACTION_SEND_MULTIPLE).putParcelableArrayListExtra(Intent.EXTRA_STREAM, arrayListOf(file, file, broken, own))
        val files = assertNotNull(menu.read(several)).files
        assertEquals(listOf("$prefix.pdf", "Shared file"), files.map { it.name })
        assertEquals("application/pdf" to 5L, files[0].let { it.mimeType to it.size })
        assertNull(files[1].size)
    }

    @Test
    fun clipboardKeepsEachFormat() {
        val activity = openActivity()
        try {
            onMain {
                clipboard.write(content(ClipPart.text("plain"), part(ClipFormat.Html, "<b>plain</b>"), part(ClipFormat.Rtf, "{rtf}")))
                assertEquals(SharedContent("plain", "<b>plain</b>"), clipboard.read())

                val png = image(10, 10, Bitmap.CompressFormat.PNG)
                clipboard.write(content(ClipPart(ClipFormat.Png, png)))
                val clip = assertNotNull(manager.primaryClip)
                assertTrue(clip.description.hasMimeType("image/png"))
                assertContentEquals(png, read(clip.getItemAt(0).uri))

                // Too long for a call to Android. A text field reads it from the file.
                val long = "ğ".repeat(1_000_000)
                clipboard.write(content(ClipPart.text(long)))
                assertEquals(long, manager.primaryClip!!.getItemAt(0).coerceToText(activity).toString())
                assertEquals(1, File(context.cacheDir, "copied").list()!!.size)

                val stored = publish("$prefix-copied.txt")
                clipboard.write(ClipEntry.files(listOf(stored), "Mac", Instant.now()))
                assertEquals(listOf("$prefix-copied.txt"), clipboard.read()?.files?.map { it.name })
                context.contentResolver.delete(Uri.parse(stored.uri), null, null)
                assertFailsWith<SessionException> { clipboard.write(ClipEntry.files(listOf(stored), "Mac", Instant.now())) }
                assertFailsWith<SessionException> { clipboard.write(content(part(ClipFormat.Rtf, "{rtf}"))) }
            }
        } finally {
            close(activity)
        }
    }

    private val manager get() = context.getSystemService(android.content.ClipboardManager::class.java)
}
