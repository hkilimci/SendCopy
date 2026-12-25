package com.sendcopy.domain

/**
 * Cuts a picture into parts for the recognition of its text. A recognizer makes a large picture smaller,
 * and then it misses text of a normal size, for example in a long screenshot.
 */
object PictureParts {
    const val SIDE = 1280
    /** Higher than a line of text, so that each line is complete in one of two parts. */
    private const val OVERLAP = 160

    /** Where the parts of one direction begin. The last one ends at the edge. */
    fun starts(length: Int): List<Int> {
        if (length <= SIDE) return listOf(0)
        val step = SIDE - OVERLAP
        val count = (length - OVERLAP + step - 1) / step
        return List(count) { it * (length - SIDE) / (count - 1) }
    }

    /** Neighbours share the lines of their overlap, so each line stays only once. */
    fun join(texts: List<String>) = texts.flatMap(String::lines).filter(String::isNotBlank).distinct().joinToString("\n")
}
