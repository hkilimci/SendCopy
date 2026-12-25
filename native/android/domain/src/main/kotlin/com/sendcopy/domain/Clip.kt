package com.sendcopy.domain

import java.time.Instant
import java.util.UUID
import kotlinx.serialization.Serializable

enum class ClipFormat { Text, Rtf, Html, Png }

enum class ClipKind { Text, RichText, Image, File }

/** One representation of copied content. Two parts are equal when their bytes are equal. */
class ClipPart(val format: ClipFormat, val data: ByteArray) {
    override fun equals(other: Any?) = other is ClipPart && format == other.format && data.contentEquals(other.data)
    override fun hashCode() = 31 * format.hashCode() + data.size

    companion object {
        fun text(text: String) = ClipPart(ClipFormat.Text, text.encodeToByteArray())
    }
}

/** A file in the shared storage of the phone. [uri] is its address there, because Android gives apps no path. */
@Serializable
data class StoredFile(val uri: String, val name: String)

/** One item of the history. It holds either content in one or more formats, or files. */
class ClipEntry(
    val id: UUID,
    val created: Instant,
    /** Name of the device where the content was copied. */
    val origin: String,
    val parts: List<ClipPart>,
    val files: List<StoredFile>,
    /** Android hides such content in its message about a copy. */
    val isSensitive: Boolean = false,
    /** The text in the picture, for the search alone. Null until the picture was read. */
    val pictureText: String? = null,
) {
    init {
        require(parts.isEmpty() != files.isEmpty()) { "An entry holds either content or files." }
        require(parts.distinctBy { it.format }.size == parts.size) { "A format can occur only once." }
    }

    val size: Long = parts.sumOf { it.data.size.toLong() }

    val kind: ClipKind = when {
        files.isNotEmpty() -> ClipKind.File
        has(ClipFormat.Png) -> ClipKind.Image
        has(ClipFormat.Rtf) || has(ClipFormat.Html) -> ClipKind.RichText
        else -> ClipKind.Text
    }

    /** Derived once, because lists read it on every redraw. */
    val title: String
    private val searchText: String
    private val foldedPictureText = foldForSearch(pictureText.orEmpty())

    /** True for a picture whose text the search does not know yet. */
    val needsReading get() = kind == ClipKind.Image && pictureText == null

    init {
        val text = if (files.isNotEmpty()) files.joinToString { it.name } else leadingText(PREVIEW_BYTES).orEmpty()
        title = shorten(text.trimStart()).ifEmpty { if (kind == ClipKind.Image) "Clipboard image" else "Text" }
        searchText = foldForSearch("${text.ifEmpty { title }}\n$origin")
    }

    fun part(format: ClipFormat): ClipPart? = parts.find { it.format == format }

    /** Copy without formatting. Null when there is no text. */
    fun plainText(now: Instant): ClipEntry? = part(ClipFormat.Text)?.let { content(listOf(it), origin, now, isSensitive) }

    /** What travels to another device: each file alone, or the content as one item. */
    fun outgoing(): List<Outgoing> =
        if (files.isEmpty()) listOf(Outgoing.Clip(this)) else files.map { Outgoing.File(SharedFile(it.uri, it.name, null, null)) }

    fun hasSameContent(other: ClipEntry) = parts == other.parts && files == other.files

    fun withPictureText(text: String) = ClipEntry(id, created, origin, parts, files, isSensitive, text.take(MAX_PICTURE_TEXT))

    /** [folded] comes from [foldForSearch]. */
    internal fun matches(folded: String) = searchText.contains(folded) || foldedPictureText.contains(folded)

    private fun has(format: ClipFormat) = part(format) != null

    /** Start of the text, without decoding a large item completely. Null when there is no text. */
    fun leadingText(maxBytes: Int): String? {
        val data = part(ClipFormat.Text)?.data ?: return null
        var end = minOf(data.size, maxBytes)
        // Do not cut a character in half: step back over UTF-8 continuation bytes.
        if (end < data.size) while (end > 0 && data[end].toInt() and 0xC0 == 0x80) end--
        return data.decodeToString(0, end)
    }

    companion object {
        private const val PREVIEW_BYTES = 4096
        private const val TITLE_LENGTH = 180
        const val MAX_PICTURE_TEXT = 10_000

        fun content(parts: List<ClipPart>, origin: String, now: Instant, isSensitive: Boolean = false) =
            ClipEntry(UUID.randomUUID(), now, origin, parts, emptyList(), isSensitive)
        fun files(files: List<StoredFile>, origin: String, now: Instant) = ClipEntry(UUID.randomUUID(), now, origin, emptyList(), files)

        private fun shorten(text: String) = when {
            text.length <= TITLE_LENGTH -> text
            text[TITLE_LENGTH - 1].isHighSurrogate() -> text.take(TITLE_LENGTH - 1)
            else -> text.take(TITLE_LENGTH)
        }
    }
}

/**
 * Ignores case. The Turkish letters İ, I, ı and i are equal. They are replaced first, because
 * `lowercase` turns İ into two characters.
 */
internal fun foldForSearch(text: String) = text.replace('İ', 'i').replace('ı', 'i').lowercase()
