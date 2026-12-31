package com.sendcopy.session

import com.sendcopy.core.NativeCore
import com.sendcopy.domain.CoreError
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.completeWith
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.put

/**
 * `Command` keeps short commands in order, and each can wait for the relay. `Local` is for what the core knows by itself, so it
 * always answers at once. `Events` waits for events, and `Own` gives a transfer or a text, which waits for its receipt, a thread.
 */
enum class CoreLane { Command, Local, Events, Own }

/**
 * @property stateDirectory only the core writes there. It must not be in a backup.
 * @property reset begins as a new device when the state cannot be read.
 */
class CoreSettings(val server: String, val stateDirectory: File, val deviceName: String, val reset: Boolean = false)

/** The Rust core. Its commands are in docs/native-apps.md. */
interface Core : AutoCloseable {
    /** [seed] opens the state of this device. */
    suspend fun connect(settings: CoreSettings, seed: ByteArray)
    /** Throws [CoreFailure]. */
    suspend fun call(request: JsonObject, lane: CoreLane = CoreLane.Command): JsonElement
    /** Asks a running transfer to stop. Its own command then reports the outcome. False while the core does not run it. */
    fun cancel(transferId: String): Boolean
    fun progress(): Map<String, RunProgress>
}

/**
 * How far a running transfer is.
 *
 * @property share finished part, from 0 to 1.
 * @property waitingFor a sentence for the user while the relay does not carry the file and the devices do not reach each other.
 */
data class RunProgress(val share: Double, val waitingFor: String? = null)

class CoreFailure(val error: CoreError) : Exception(error.message)

/** A problem that the user can understand and solve. */
class SessionException(message: String) : Exception(message)

class CoreClient : Core {
    private val native = NativeCore()
    private val commands = worker("sendcopy.command")
    private val local = worker("sendcopy.local")
    private val events = worker("sendcopy.events")

    override suspend fun connect(settings: CoreSettings, seed: ByteArray) {
        val configuration = buildJsonObject {
            put("server", settings.server)
            put("stateDirectory", settings.stateDirectory.path)
            put("deviceName", settings.deviceName)
            put("platform", "android")
            put("reset", settings.reset)
        }.toString()
        run(CoreLane.Command) { native.connect(configuration, seed) }
    }

    override suspend fun call(request: JsonObject, lane: CoreLane) = run(lane) { native.call(request.toString()) }

    override fun cancel(transferId: String) = native.cancel(transferId)

    override fun progress(): Map<String, RunProgress> = (decode(native.progress()) as JsonObject).mapNotNull { (id, transfer) ->
        val total = transfer.number("totalBytes") ?: 0.0
        val waitingFor = transfer.text("waitingFor")
        if (total <= 0 && waitingFor == null) null
        else id to RunProgress(if (total > 0) minOf(1.0, (transfer.number("bytesProcessed") ?: 0.0) / total) else 0.0, waitingFor)
    }.toMap()

    /** Commands that still wait return `disconnected`. */
    override fun close() {
        native.close()
        commands.shutdown()
        local.shutdown()
        events.shutdown()
    }

    private suspend fun run(lane: CoreLane, call: () -> String): JsonElement {
        val done = CompletableDeferred<JsonElement>()
        val job = Runnable { done.completeWith(runCatching { decode(call()) }) }
        when (lane) {
            CoreLane.Command -> commands.execute(job)
            CoreLane.Local -> local.execute(job)
            CoreLane.Events -> events.execute(job)
            CoreLane.Own -> thread("sendcopy.transfer", job).start()
        }
        return done.await()
    }

    private companion object {
        /** Rust runs transfers on the calling thread, and debug builds need more than the default stack. */
        const val STACK_SIZE = 8L * 1024 * 1024

        fun thread(name: String, body: Runnable) = Thread(null, body, name, STACK_SIZE).apply { isDaemon = true }
        fun worker(name: String): ExecutorService = Executors.newSingleThreadExecutor { thread(name, it) }

        fun decode(response: String): JsonElement {
            val envelope = Json.parseToJsonElement(response) as JsonObject
            if ((envelope["ok"] as? JsonPrimitive)?.booleanOrNull == true) return envelope["value"] ?: JsonNull
            val error = envelope["error"] ?: JsonNull
            throw CoreFailure(CoreError(error.text("code") ?: "unknown", error.text("message") ?: "The core failed.", error.text("reason")))
        }
    }
}

internal fun request(op: String, fields: JsonObjectBuilder.() -> Unit = {}) = buildJsonObject {
    put("op", op)
    fields()
}

/** Null when the field is missing or not a string. */
internal fun JsonElement.text(field: String): String? = ((this as? JsonObject)?.get(field) as? JsonPrimitive)?.takeIf { it.isString }?.content

internal fun JsonElement.number(field: String): Double? = ((this as? JsonObject)?.get(field) as? JsonPrimitive)?.takeIf { !it.isString }?.doubleOrNull

internal fun JsonElement.flag(field: String): Boolean? = ((this as? JsonObject)?.get(field) as? JsonPrimitive)?.booleanOrNull

/** Null when the field is missing or no list. */
internal fun JsonElement.list(field: String): List<JsonElement>? = (this as? JsonObject)?.get(field) as? JsonArray
