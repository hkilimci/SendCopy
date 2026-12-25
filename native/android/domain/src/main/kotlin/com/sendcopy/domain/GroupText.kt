package com.sendcopy.domain

/** Decides which copied text goes to the group by itself. A text never goes back to the group that it came from. */
class GroupText {
    private var last: String? = null

    /** The text of an item that the user just copied, if the group should get it. */
    fun next(text: String?): String? {
        if (text.isNullOrBlank() || text == last || messageSize(text) > MAX_BYTES) return null
        last = text
        return text
    }

    /** The group did not get this text, so the user can copy it again. */
    fun failed(text: String) {
        if (text == last) last = null
    }

    fun received(text: String?) {
        if (text != null) last = text
    }

    /** A quote or a line break takes more space in a message than in the text. */
    private fun messageSize(text: String) = text.encodeToByteArray().sumOf {
        val byte = it.toInt()
        when {
            byte in 0..31 -> 6
            byte == '"'.code || byte == '\\'.code -> 2
            else -> 1
        }
    }

    private companion object {
        /** The relay takes messages of up to 512 KB. */
        const val MAX_BYTES = 400_000
    }
}
