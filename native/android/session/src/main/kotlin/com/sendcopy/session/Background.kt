package com.sendcopy.session

import java.util.concurrent.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** Work that lives as long as the session, and not only as long as the screen that started it. */
internal class Background(private val scope: CoroutineScope) {
    private val messages = MutableSharedFlow<String>(extraBufferCapacity = 64, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    val notices: SharedFlow<String> = messages.asSharedFlow()

    fun notify(message: String) {
        messages.tryEmit(message)
    }

    /** Reports a failure, because no caller waits for this work. */
    fun launch(problem: String = "", work: suspend () -> Unit) {
        scope.launch {
            try {
                work()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                notify(problem + error.text)
            }
        }
    }

    /** Finishes [work] even when the caller goes away, for example because the phone was turned. */
    suspend fun <T> complete(work: suspend () -> T): T = scope.async { work() }.await()
}

internal val Exception.text get() = message ?: javaClass.simpleName

/** Saves the newest value of [state], one write after another. */
internal class StateWriter<T : Any>(private val state: StateFlow<T>, private val io: CoroutineDispatcher, isSaved: Boolean = true, private val write: (T) -> Unit) {
    private val lock = Mutex()
    private var saved: T? = state.value.takeIf { isSaved }

    /** Returns when the state of this moment, or a newer one, is on disk. A failed write is tried again by the next call. */
    suspend fun save(always: Boolean = false) = lock.withLock {
        val snapshot = state.value
        if (always || snapshot !== saved) {
            withContext(io) { write(snapshot) }
            saved = snapshot
        }
    }

    suspend fun flush() = save()
}
