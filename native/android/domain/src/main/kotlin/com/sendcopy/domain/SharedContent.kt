package com.sendcopy.domain

import java.time.Instant

/**
 * A file that another app shared with SendCopy. The permission to read [uri] is temporary, so the
 * file is copied before it is sent. The other app also chose the name, the type and the size.
 */
data class SharedFile(val uri: String, val name: String, val mimeType: String?, val size: Long?) {
    /** The history keeps a copy of a shared image. It does not keep other files, because their address stops working. */
    val belongsInHistory get() = mimeType?.startsWith("image/", ignoreCase = true) == true

    companion object {
        /** The phone needs some space for itself while a large file is copied. */
        const val RESERVE = 200L * 1024 * 1024

        /** Space that stays free next to a copy of this size. A nearly full phone can still send small files. */
        fun reserve(size: Long): Long = minOf(size, RESERVE)

        /** Why a file of this size cannot be sent. Null when it can. [free] is the space for the copy. */
        fun problem(size: Long, free: Long): String? = when {
            size <= 0 -> "The file is empty."
            size > free - reserve(size) -> "This phone does not have enough free space to prepare it."
            else -> null
        }
    }
}

/** One thing to send. Each becomes a transfer of its own. */
sealed interface Outgoing {
    data class Clip(val entry: ClipEntry) : Outgoing
    data class File(val file: SharedFile) : Outgoing
}

/** What the user chose in the share menu of another app. It can hold text and files at once, for example a picture with its link. */
data class SharedContent(
    val text: String? = null,
    val html: String? = null,
    val files: List<SharedFile> = emptyList(),
    /** Another app marked the text as private, for example a password. */
    val isSensitive: Boolean = false,
) {
    val isEmpty get() = text.isNullOrBlank() && files.isEmpty()

    /** The shared text as a history item. Null when there is none. */
    fun textEntry(origin: String, now: Instant): ClipEntry? {
        if (text.isNullOrBlank()) return null
        val formatted = html?.takeIf { it.isNotBlank() }?.let { ClipPart(ClipFormat.Html, it.encodeToByteArray()) }
        return ClipEntry.content(listOfNotNull(ClipPart.text(text), formatted), origin, now, isSensitive)
    }

    fun outgoing(origin: String, now: Instant): List<Outgoing> =
        files.map { Outgoing.File(it) } + listOfNotNull(textEntry(origin, now)?.let { Outgoing.Clip(it) })
}
