package com.sendcopy.presentation

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipHistory
import com.sendcopy.domain.ClipKind
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.PngImage
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.StoredFile
import com.sendcopy.session.RelaySession
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** The clipboard of the phone. Both calls throw an exception with a message for the user. */
interface Clipboard {
    /** Android 13 and later show by themselves what was copied. */
    val confirmsCopies: Boolean
    suspend fun write(entry: ClipEntry)
    /** Null when the clipboard is empty. Android tells the user that the app reads it, so call it only for a button. */
    suspend fun read(): SharedContent?
    /**
     * What the user copied in another app since the last call. Null when there is nothing new, and while the app
     * has no focus. It does not read the clipboard for content that it already knows.
     */
    suspend fun readNew(): SharedContent?
    /** The next [readNew] ignores what is on the clipboard now. */
    fun skipNew()
}

data class ClipRow(val id: UUID, val kind: ClipKind, val title: String, val detail: String, val age: String, val isPinned: Boolean)

data class HistoryUi(
    val rows: List<ClipRow>,
    /** Why the list has no rows. */
    val emptyText: String?,
    val canClear: Boolean,
)

/** The content of one item. Formatted text is shown as plain text, because it can come from another device. */
sealed interface Preview {
    data class Text(val text: String, val isCut: Boolean) : Preview
    class Image(val png: ByteArray) : Preview
    data class Files(val files: List<StoredFile>) : Preview
    data class Nothing(val reason: String) : Preview
}

/** The item that the user opened. */
class ClipDetail(val row: ClipRow, val preview: Preview, val hasFormatting: Boolean) {
    override fun equals(other: Any?) = other is ClipDetail && row == other.row
    override fun hashCode() = row.hashCode()
}

/** The history list with its search and filter, and the item that is open. */
class HistoryModel internal constructor(
    private val session: RelaySession,
    private val clipboard: Clipboard,
    private val activity: Activity,
    private val clock: Clock,
    scope: CoroutineScope,
    minute: StateFlow<Instant>,
) {
    private val library = session.history
    private val searchText = MutableStateFlow("")
    private val kind = MutableStateFlow<ClipKind?>(null)
    private val opened = MutableStateFlow<UUID?>(null)

    val search: StateFlow<String> = searchText.asStateFlow()
    /** Null shows all kinds. */
    val filter: StateFlow<ClipKind?> = kind.asStateFlow()

    val state: StateFlow<HistoryUi> = scope.derive(library.current, library.unreadableCount, searchText, kind, minute) {
        val history = library.current.value
        val rows = history.view(kind.value, searchText.value).map { row(it, history) }
        HistoryUi(rows, emptyText(history).takeIf { rows.isEmpty() }, history.entries.isNotEmpty() || library.unreadableCount.value > 0)
    }

    /** Null while the list is shown, and also when the open item was deleted. */
    val detail: StateFlow<ClipDetail?> = scope.derive(library.current, opened, minute) {
        val history = library.current.value
        opened.value?.let(::entry)?.let { ClipDetail(row(it, history), preview(it), it.kind == ClipKind.RichText && it.part(ClipFormat.Text) != null) }
    }

    fun search(text: String) {
        searchText.value = text
    }

    fun filter(kind: ClipKind?) {
        this.kind.value = kind
    }

    fun open(id: UUID) {
        opened.value = id
    }

    fun closeDetail() {
        opened.value = null
    }

    /** The content of a row, for example for a small picture in the list. Null when it was deleted. */
    fun entry(id: UUID): ClipEntry? = library.current.value.entries.find { it.id == id }

    fun addFromClipboard() = activity.attempt {
        val content = clipboard.read()
        activity.note(
            when {
                content == null || content.isEmpty -> "The clipboard is empty."
                content.isSensitive -> "This content is marked as private, so it stays out of the history."
                session.remember(content) > 0 -> "Added to the history."
                else -> "Only text and images up to the size limit can be added. Use the share menu to send files."
            }
        )
    }

    /** The app calls this when the user can use its window, because Android gives the clipboard only to that app. */
    fun noticeClipboard() = activity.attempt {
        if (!session.settings.value.sharesCopies) clipboard.skipNew()
        else clipboard.readNew()?.takeIf { !it.isSensitive && it.files.isEmpty() && !it.isEmpty }?.let { session.remember(it) }
    }

    fun copy(id: UUID, isPlain: Boolean = false) {
        val entry = entry(id) ?: return
        activity.attempt("Copied to the clipboard.".takeIf { !clipboard.confirmsCopies }) {
            clipboard.write((if (isPlain) entry.plainText(clock.instant()) else null) ?: entry)
        }
    }

    /** For another device of the user, so it stays out of the history and out of the group. */
    fun copyCode(code: String) = activity.attempt { clipboard.write(ClipEntry.content(listOf(ClipPart.text(code)), "", clock.instant(), isSensitive = true)) }

    fun togglePin(id: UUID) {
        if (library.current.value.isPinned(id)) library.unpin(id)
        else if (!library.pin(id)) activity.note("Pinned items are limited to ${ClipHistory.MAX_PINS} and ${Texts.size(ClipHistory.MAX_BYTES)}. Unpin one first.")
    }

    fun delete(id: UUID) = library.remove(id)

    fun clear() {
        library.clear()
        activity.note(if (library.current.value.entries.isEmpty()) "History cleared." else "History cleared. Pinned items stay.")
    }

    private fun row(entry: ClipEntry, history: ClipHistory) = ClipRow(
        entry.id, entry.kind, entry.title, "${Texts.kind(entry.kind)} · ${entry.origin}",
        Texts.age(Duration.between(entry.created, clock.instant())), history.isPinned(entry.id),
    )

    private fun emptyText(history: ClipHistory) =
        if (history.entries.isEmpty()) "Tap Paste to keep what you copied, or share something to SendCopy." else "No matches"

    private fun preview(entry: ClipEntry): Preview {
        if (entry.files.isNotEmpty()) return Preview.Files(entry.files)
        val png = entry.part(ClipFormat.Png)?.data
        if (png != null && PngImage.isSafe(png)) return Preview.Image(png)
        val text = entry.leadingText(MAX_PREVIEW_BYTES) ?: return Preview.Nothing(if (png != null) "This image cannot be shown." else "This item has no plain text.")
        return Preview.Text(text, isCut = (entry.part(ClipFormat.Text)?.data?.size ?: 0) > MAX_PREVIEW_BYTES)
    }

    private companion object {
        /** A text view becomes very slow with more. */
        const val MAX_PREVIEW_BYTES = 100_000
    }
}
