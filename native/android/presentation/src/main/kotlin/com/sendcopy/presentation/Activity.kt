package com.sendcopy.presentation

import java.util.concurrent.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch

/** A message for the user. The number tells two equal messages apart. */
data class Message(val number: Int, val text: String)

/** What the app is doing now, and the last message for the user. */
class Activity internal constructor(private val scope: CoroutineScope) {
    private val lastMessage = MutableStateFlow<Message?>(null)
    private val label = MutableStateFlow<String?>(null)
    private var number = 0

    val message: StateFlow<Message?> = lastMessage.asStateFlow()
    /** The longer action that runs now. Buttons that would start another one are off meanwhile. */
    val current: StateFlow<String?> = label.asStateFlow()

    fun note(text: String) {
        lastMessage.value = Message(++number, text)
    }

    /** The screen has shown this message. A newer one stays. */
    fun shown(message: Message) {
        lastMessage.compareAndSet(message, null)
    }

    /** Runs one longer action at a time. */
    internal fun run(name: String, done: String? = null, action: suspend () -> Unit) {
        if (label.value != null) return
        label.value = name
        attempt(done) {
            try {
                action()
            } finally {
                label.value = null
            }
        }
    }

    /** Runs an action that may overlap with others. A failure becomes the message. */
    internal fun attempt(done: String? = null, action: suspend () -> Unit) {
        scope.launch {
            val before = number
            try {
                action()
                // The action may have reported something more important meanwhile.
                if (done != null && number == before) note(done)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                note(error.message ?: "Something went wrong.")
            }
        }
    }
}

/** State that is computed again when one of [sources] changes. Equal results do not redraw a screen. */
internal fun <T> CoroutineScope.derive(vararg sources: Flow<Any?>, compute: () -> T): StateFlow<T> =
    combine(sources.asList()) { compute() }.stateIn(this, SharingStarted.Eagerly, compute())
