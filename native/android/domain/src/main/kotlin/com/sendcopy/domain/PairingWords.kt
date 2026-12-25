package com.sendcopy.domain

/** The four words of a pairing code, one for each box. */
data class PairingWords(val words: List<String> = List(COUNT) { "" }) {
    val code get() = words.joinToString("-")
    val isComplete get() = words.none { it.isEmpty() }

    /** [next] is the box for the next word, or null while the user still types this one. */
    data class Typed(val words: PairingWords, val next: Int?)

    /** Puts typed or pasted text into a box. A space or hyphen ends a word, and the rest goes into the next boxes. */
    fun typed(text: String, box: Int): Typed {
        val parts = text.lowercase().split(SEPARATOR)
        if (parts.size == 1) return Typed(with(box, parts), null)
        val typed = parts.filter { it.isNotEmpty() }
        if (typed.isEmpty()) return Typed(with(box, listOf("")), null)
        // A complete code fills all boxes, wherever it was pasted.
        val first = if (typed.size >= COUNT) 0 else box
        val last = minOf(first + typed.size, COUNT) - 1
        return Typed(with(first, typed), minOf(if (parts.last().isEmpty()) last + 1 else last, COUNT - 1))
    }

    private fun with(first: Int, typed: List<String>) = PairingWords(words.mapIndexed { i, word -> typed.getOrNull(i - first) ?: word })

    companion object {
        const val COUNT = 4
        private val SEPARATOR = Regex("[^\\p{L}]")

        /** Null when [text] is not a pairing code. */
        fun parse(text: String): PairingWords? {
            val words = text.trim().lowercase().split(Regex("[\\s-]+"))
            return PairingWords(words).takeIf { words.size == COUNT && words.all { word -> word.isNotEmpty() && word.all(Char::isLetter) } }
        }
    }
}
