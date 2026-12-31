package com.sendcopy.presentation

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.Peer
import com.sendcopy.domain.SharedContent
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** The question "Send to which device?". */
data class SendUi(
    val title: String,
    val peers: List<PeerRow>,
    /** Why there is no device to choose. */
    val hint: String?,
    val canUseCode: Boolean,
)

/** Content that waits until the user chooses where it goes. It comes from the share menu, the file picker or the history. */
class SendModel internal constructor(private val session: RelaySession, private val activity: Activity, scope: CoroutineScope) {
    private sealed interface Content {
        /** It enters the history when it is sent. */
        class Shared(val content: SharedContent) : Content
        class Item(val entry: ClipEntry) : Content
    }

    private val content = MutableStateFlow<Content?>(null)

    /** Null when nothing waits. */
    val state: StateFlow<SendUi?> = scope.derive(content, session.devices.list, session.state, session.relay, session.codes.share, session.meetings.groupCode, session.transfers.jobs, session.transfers.progress) {
        content.value?.let { SendUi(titleOf(it), targets().map(::PeerRow), hint(), canUseCode(it)) }
    }

    fun begin(shared: SharedContent) {
        if (shared.isEmpty) activity.note("There is nothing to send.") else content.value = Content.Shared(shared)
    }

    fun begin(entry: ClipEntry) {
        content.value = Content.Item(entry)
    }

    fun cancel() {
        content.value = null
    }

    fun sendTo(peerId: String) {
        val peer = targets().find { it.id == peerId && it.isOnline } ?: return
        finish("Sending to ${peer.name}…") { send(it, peer) }
    }

    fun sendByCode() = finish("Scan or enter the code on the other device.") {
        when (it) {
            is Content.Shared -> session.shareByCode(it.content)
            is Content.Item -> session.codes.share(it.entry.outgoing())
        }
    }

    /** The group and the known devices. Those that cannot get something now are off. */
    private fun targets(): List<Peer> = session.devices.list.value.group?.members.orEmpty() + session.outside().map { it.peer }

    private suspend fun send(content: Content, peer: Peer) = when (content) {
        is Content.Shared -> session.send(content.content, peer)
        is Content.Item -> session.transfers.send(content.entry.outgoing(), peer)
    }

    /** Closes the question at once, because a large file takes some time. After a failure the user can choose again. */
    private fun finish(done: String, action: suspend (Content) -> Unit) {
        val chosen = content.value ?: return
        content.value = null
        activity.attempt(done) {
            try {
                action(chosen)
            } catch (error: Exception) {
                content.compareAndSet(null, chosen)
                throw error
            }
        }
    }

    private fun titleOf(content: Content) = when (content) {
        is Content.Item -> content.entry.title
        is Content.Shared -> {
            val files = content.content.files
            when (files.size) {
                0 -> content.content.text.orEmpty().trim().take(MAX_TITLE)
                1 -> files[0].name
                else -> "${files.size} files"
            }
        }
    }

    /** A code carries one item. */
    private fun canUseCode(content: Content): Boolean {
        val items = when (content) {
            is Content.Item -> content.entry.files.size.coerceAtLeast(1)
            is Content.Shared -> content.content.files.size + if (content.content.text.isNullOrBlank()) 0 else 1
        }
        return items == 1 && session.state.value == ConnectionState.Online && session.codes.share.value == null &&
            session.meetings.groupCode.value == null && !session.transfers.isStartingByCode
    }

    private fun hint(): String? = when {
        session.relay.value == null -> "Connect to a relay in Settings first."
        session.state.value != ConnectionState.Online -> "Connecting…"
        targets().any { it.isOnline } -> null
        targets().isNotEmpty() -> "No other device is online. Open SendCopy there."
        session.devices.list.value.group == null -> "This phone is not in a group. Pair it in Devices, or use a one-time code."
        else -> "There are no other devices in your group yet."
    }

    private companion object {
        const val MAX_TITLE = 180
    }
}
