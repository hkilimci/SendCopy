package com.sendcopy.domain

/** Names on this phone for files that another device named. The other device is not trusted. */
object ReceivedFile {
    private const val FALLBACK = "Received file"
    /** Android allows 255 bytes, not characters. The rest is for the number that Android adds when the name is taken. */
    private const val MAX_BYTES = 240
    private const val MAX_EXTENSION_BYTES = 32

    /** Returns a name that stays in its folder and that the shared storage keeps unchanged. */
    fun safeName(name: String): String {
        val safe = name.substring(name.lastIndexOfAny(charArrayOf('/', '\\')) + 1)
            .filterNot(::isInvisible)
            // The shared storage follows the rules of FAT.
            .map { if (it in "<>:\"|?*") '_' else it }.joinToString("")
            .trimStart().trimEnd(' ', '.', '\u00A0')
        return when {
            safe.isEmpty() -> FALLBACK
            // Android hides files that start with a dot, and ".nomedia" would hide the whole folder from the gallery.
            safe.startsWith('.') -> limit("_$safe")
            else -> limit(safe)
        }
    }

    private fun limit(name: String): String {
        if (bytes(name) <= MAX_BYTES) return name
        val dot = name.lastIndexOf('.')
        val extension = if (dot > 0 && bytes(name.substring(dot)) <= MAX_EXTENSION_BYTES) name.substring(dot) else ""
        var stem = name.removeSuffix(extension)
        while (bytes(stem) + bytes(extension) > MAX_BYTES) stem = stem.substring(0, stem.offsetByCodePoints(stem.length, -1))
        return stem.trimEnd(' ', '.') + extension
    }

    private fun bytes(text: String) = text.encodeToByteArray().size

    /** Control characters, and direction marks that make "apk" look like another extension. */
    private fun isInvisible(c: Char) = c.isISOControl() || c in "\u200E\u200F\u061C\u2028\u2029" || c in '\u202A'..'\u202E' || c in '\u2066'..'\u2069'
}
