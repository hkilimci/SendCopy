package com.sendcopy.domain

import java.time.Instant
import java.util.UUID

/**
 * Copied and received items, newest first. Each change returns a new history, so a snapshot can be
 * saved on another thread. A call that changes nothing returns the same instance.
 */
class ClipHistory private constructor(
    val entries: List<ClipEntry>,
    /** Pinned items in the order in which the user pinned them. */
    val pins: List<UUID>,
) {
    fun isPinned(id: UUID) = id in pins

    fun insert(entry: ClipEntry): ClipHistory {
        if (entry.size > MAX_BYTES) return this
        // Adding a pinned item again replaces the entry, so its pin moves to the new one.
        val copies = entries.filter(entry::hasSameContent)
        val same = copies.map { it.id }.toSet()
        // The same picture has the same text.
        val added = if (entry.pictureText == null) copies.firstNotNullOfOrNull { it.pictureText }?.let(entry::withPictureText) ?: entry else entry
        val newPins = pins.map { if (it in same) entry.id else it }.distinct()
        // Pinned items do not use up the limits. Otherwise full pins would push out every new item.
        var count = 0
        var bytes = 0L
        val kept = (listOf(added) + entries.filter { it.id !in same }).filter {
            it.id in newPins || (++count <= MAX_ENTRIES && run { bytes += it.size; bytes <= MAX_BYTES })
        }
        return ClipHistory(kept, newPins)
    }

    /**
     * Changes nothing when there are too many pins or when they are too large. The history is in
     * memory, and a phone gives an app much less of it than a PC does.
     */
    fun pin(id: UUID): ClipHistory {
        val entry = entries.find { it.id == id } ?: return this
        val fits = pins.size < MAX_PINS && entries.sumOf { if (isPinned(it.id)) it.size else 0 } + entry.size <= MAX_BYTES
        return if (fits && !isPinned(id)) ClipHistory(entries, pins + id) else this
    }

    /** The item then counts for the limits again, but only the next insert applies them. */
    fun unpin(id: UUID) = if (isPinned(id)) ClipHistory(entries, pins - id) else this

    fun setPictureText(id: UUID, text: String) =
        if (entries.any { it.id == id }) ClipHistory(entries.map { if (it.id == id) it.withPictureText(text) else it }, pins) else this

    fun remove(id: UUID) = keep(pins - id) { it.id != id }

    /** Deletes unpinned items that were added before [limit]. */
    fun removeOlderThan(limit: Instant) = keep(pins) { it.created >= limit || isPinned(it.id) }

    /** Pinned items stay until they are unpinned or deleted. */
    fun clear() = keep(pins) { isPinned(it.id) }

    /** The rows of the list: pinned items first, then the others. */
    fun view(kind: ClipKind? = null, search: String = ""): List<ClipEntry> {
        val folded = foldForSearch(search.trim())
        val (pinned, others) = entries.filter { (kind == null || it.kind == kind) && it.matches(folded) }.partition { isPinned(it.id) }
        return pinned.sortedBy { pins.indexOf(it.id) } + others
    }

    private fun keep(pins: List<UUID>, condition: (ClipEntry) -> Boolean): ClipHistory {
        val kept = entries.filter(condition)
        return if (kept.size == entries.size) this else ClipHistory(kept, pins)
    }

    companion object {
        /** For unpinned items, and again for pinned ones. */
        const val MAX_BYTES = 32L * 1024 * 1024
        const val MAX_ENTRIES = 500
        const val MAX_PINS = 9

        val Empty = ClipHistory(emptyList(), emptyList())

        /** Restores a saved history. Pins of items that are gone are dropped. */
        fun restore(entries: List<ClipEntry>, pins: List<UUID>) = pins.fold(ClipHistory(entries.toList(), emptyList()), ClipHistory::pin)
    }
}
