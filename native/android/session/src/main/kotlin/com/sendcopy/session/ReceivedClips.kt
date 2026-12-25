package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.GroupText
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow

/** Clipboard content from other devices. The app puts it on the clipboard of the phone when the user wants that. */
internal class ReceivedClips(private val settings: StateFlow<SessionSettings>, private val groupText: GroupText) {
    private val clips = MutableSharedFlow<ClipEntry>(extraBufferCapacity = 16, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    val toCopy: SharedFlow<ClipEntry> = clips.asSharedFlow()

    /** What the user can do with the content now. */
    val hint get() = if (settings.value.copiesReceived) "It is ready to paste." else "Select it to copy."

    /** Call this when the content is in the history. */
    fun accept(entry: ClipEntry) {
        groupText.received(entry.part(ClipFormat.Text)?.data?.decodeToString())
        if (settings.value.copiesReceived) clips.tryEmit(entry)
    }
}
