package com.sendcopy.platform

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import androidx.core.content.FileProvider
import androidx.core.content.edit
import androidx.core.net.toUri
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.SharedContent
import com.sendcopy.presentation.Clipboard
import com.sendcopy.session.SessionException
import java.io.File
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Gives other apps the files behind the clipboard. */
class CopiedFiles : FileProvider()

/** The clipboard of the phone. Android has no format for RTF, so such an item is copied as its other formats. */
class PhoneClipboard(private val context: Context, private val storage: SharedStorage) : Clipboard {
    private val manager = context.getSystemService(ClipboardManager::class.java)
    private val folder = File(context.cacheDir, "copied")
    /** Survives a restart, because the group must not get an old text again. */
    private val settings = context.getSharedPreferences("clipboard", Context.MODE_PRIVATE)

    override val confirmsCopies = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU

    override suspend fun write(entry: ClipEntry) {
        val clip = withContext(Dispatchers.IO) { if (entry.files.isNotEmpty()) filesClip(entry) else contentClip(entry) }
        if (entry.isSensitive) clip.description.extras = PersistableBundle().apply { putBoolean(SENSITIVE, true) }
        try {
            manager.setPrimaryClip(clip)
        } catch (_: SecurityException) {
            throw SessionException("The file is no longer in Downloads.")
        } catch (_: RuntimeException) {
            throw SessionException("Android does not accept this item on the clipboard.")
        }
    }

    override suspend fun readNew(): SharedContent? {
        // The description tells the time of the copy, and Android shows no message about it.
        val description = manager.primaryClipDescription ?: return null
        if (description.timestamp == settings.getLong(SEEN, 0)) return null
        skipNew()
        return if (description.label == LABEL) null else read()
    }

    override fun skipNew() {
        val description = manager.primaryClipDescription ?: return
        settings.edit { putLong(SEEN, description.timestamp) }
    }

    override suspend fun read(): SharedContent? {
        // Null also while the app has no focus.
        val clip = manager.primaryClip ?: return null
        val items = (0 until clip.itemCount).map(clip::getItemAt)
        val files = withContext(Dispatchers.IO) { items.mapNotNull { it.uri }.mapNotNull(storage::describe) }
        val texts = items.mapNotNull { it.text?.toString() }
        return SharedContent(texts.joinToString("\n").ifEmpty { null }, items.singleOrNull()?.htmlText, files, clip.description.extras?.getBoolean(SENSITIVE) == true)
    }

    private fun filesClip(entry: ClipEntry): ClipData {
        val uris = entry.files.map { it.uri.toUri() }
        val types = uris.map { context.contentResolver.getType(it) ?: throw SessionException("The file is no longer in Downloads.") }
        return clip(types.distinct(), uris.map(ClipData::Item))
    }

    private fun contentClip(entry: ClipEntry): ClipData {
        fun textOf(format: ClipFormat) = entry.part(format)?.data?.decodeToString()?.ifEmpty { null }
        val png = entry.part(ClipFormat.Png)?.data
        val text = textOf(ClipFormat.Text)
        // Without plain text many apps cannot paste the item.
        val html = textOf(ClipFormat.Html)?.takeIf { text != null && it.length + text.length <= MAX_CHARACTERS }
        folder.deleteRecursively()
        val types = mutableListOf<String>()
        if (html != null) types += ClipDescription.MIMETYPE_TEXT_HTML
        if (text != null) types += ClipDescription.MIMETYPE_TEXT_PLAIN
        if (png != null) types += "image/png"
        return when {
            types.isEmpty() -> throw SessionException("Android cannot copy this format.")
            // Apps read such a text from the file when the user pastes it.
            text != null && text.length > MAX_CHARACTERS ->
                clip(listOf(ClipDescription.MIMETYPE_TEXT_PLAIN), listOf(ClipData.Item(offer(text.encodeToByteArray(), "txt"))))
            else -> clip(types, listOf(ClipData.Item(text, html, null, png?.let { offer(it, "png") })))
        }
    }

    private fun clip(types: List<String>, items: List<ClipData.Item>) =
        ClipData(ClipDescription(LABEL, types.toTypedArray()), items.first()).apply { items.drop(1).forEach(::addItem) }

    /** Only the last copied item keeps its file. */
    private fun offer(content: ByteArray, extension: String): Uri {
        folder.mkdirs()
        val file = File(folder, "${UUID.randomUUID()}.$extension").apply { writeBytes(content) }
        return FileProvider.getUriForFile(context, "${context.packageName}.copied", file)
    }

    private companion object {
        /** Marks what SendCopy itself has copied. */
        const val LABEL = "SendCopy"
        const val SEEN = "seen"
        /** All apps share one megabyte for their calls to Android, and a character needs two bytes. */
        const val MAX_CHARACTERS = 200_000
        /** `ClipDescription.EXTRA_IS_SENSITIVE`, which has a name only from Android 13 on. */
        const val SENSITIVE = "android.content.extra.IS_SENSITIVE"
    }
}
