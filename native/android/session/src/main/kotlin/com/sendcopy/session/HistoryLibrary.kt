package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipHistory
import java.time.Clock
import java.time.Duration
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext

/** The history of this phone. The main thread changes it, and an IO thread writes it to disk. */
class HistoryLibrary internal constructor(
    store: HistoryStore,
    loaded: ClipHistory,
    private val files: PhoneFiles,
    private val clock: Clock,
    private val io: CoroutineDispatcher,
    private val background: Background,
) {
    private val history = MutableStateFlow(loaded)
    private val unreadable = MutableStateFlow(store.unreadableCount)
    private val forgetUnreadable = AtomicBoolean()
    private var isReading = false
    private var canRead = true
    private val writer = StateWriter(history, io) {
        // Reset before the write, because the user can clear the history again meanwhile.
        val forget = forgetUnreadable.getAndSet(false)
        try {
            if (forget) store.forgetUnreadable()
            store.save(it)
        } catch (error: Exception) {
            if (forget) forgetUnreadable.set(true)
            throw error
        }
    }

    val current: StateFlow<ClipHistory> = history.asStateFlow()
    /** Entries that could not be read at the start. They stay on disk until the user clears the history. */
    val unreadableCount: StateFlow<Int> = unreadable.asStateFlow()

    /** Returns false when the entry is too large. */
    fun add(entry: ClipEntry): Boolean {
        val next = history.value.insert(entry)
        apply(next)
        return next.entries.firstOrNull()?.id == entry.id
    }

    fun remove(id: UUID) = apply(history.value.remove(id))
    fun unpin(id: UUID) = apply(history.value.unpin(id))

    /** Returns false when there is no space for another pinned item. */
    fun pin(id: UUID): Boolean {
        apply(history.value.pin(id))
        return history.value.isPinned(id)
    }

    /** Pinned items stay. */
    fun clear() {
        forgetUnreadable.set(true)
        unreadable.value = 0
        history.value = history.value.clear()
        background.launch(PROBLEM) { writer.save(always = true) }
    }

    /** Returns when the entry is on disk. Received content is confirmed or deleted only after that. */
    internal suspend fun keep(entry: ClipEntry) {
        val next = history.value.insert(entry)
        if (next === history.value) throw SessionException("The content is too large for the history.")
        history.value = next
        readPictures()
        writer.save()
    }

    internal fun removeOlderThan(age: Duration) = apply(history.value.removeOlderThan(clock.instant() - age))

    internal suspend fun flush() = writer.save()

    /** The user opened the app. A part of Android that was missing may be there now. */
    internal fun readPicturesAgain() {
        canRead = true
        readPictures()
    }

    /** Makes the text in pictures searchable, one picture after the other. */
    private fun readPictures() {
        if (isReading || !canRead) return
        val entry = history.value.entries.find { it.needsReading } ?: return
        val png = entry.part(ClipFormat.Png)?.data ?: return
        isReading = true
        background.launch {
            val text = try {
                withContext(io) { files.textIn(png) }
            } finally {
                isReading = false
            }
            if (text == null) canRead = false else apply(history.value.setPictureText(entry.id, text))
            readPictures()
        }
    }

    private fun apply(next: ClipHistory) {
        if (next === history.value) return
        history.value = next
        readPictures()
        background.launch(PROBLEM) { writer.save() }
    }

    private companion object {
        const val PROBLEM = "The history could not be saved: "
    }
}
