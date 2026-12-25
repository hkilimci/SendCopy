package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.CoreError
import com.sendcopy.domain.Outgoing
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.StoredFile
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.yield
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

fun json(text: String): JsonElement = Json.parseToJsonElement(text)

/** Waits until the condition holds, and lets the session work meanwhile. */
suspend fun until(what: String, seconds: Long = 5, condition: () -> Boolean) {
    val end = System.nanoTime() + Duration.ofSeconds(seconds).toNanos()
    while (!condition()) {
        if (System.nanoTime() > end) throw AssertionError("Did not happen: $what")
        delay(5)
    }
}

class MemorySecrets : SecretStore {
    val values: MutableMap<String, ByteArray> = ConcurrentHashMap()
    override fun read(name: String) = values[name]
    override fun write(name: String, value: ByteArray) { values[name] = value }
    override fun remove(name: String) { values.remove(name) }
}

class TestClock(var now: Instant = Instant.parse("2026-12-23T09:00:00Z")) : Clock() {
    override fun instant() = now
    override fun getZone(): ZoneId = ZoneOffset.UTC
    override fun withZone(zone: ZoneId?) = this
}

class TempFolder : AutoCloseable {
    val root: File = Files.createTempDirectory("sendcopy-test-").toFile()
    operator fun get(name: String) = File(root, name)
    override fun close() { root.deleteRecursively() }
}

/** The Downloads folder and the other apps. An address is `test:` and a path. */
class TestFiles(private val downloads: File) : PhoneFiles {
    var publishProblem: Exception? = null
    /** Runs on the IO thread before a file is stored. */
    var beforePublish: () -> Unit = {}
    var png: ByteArray? = null
    /** What the test pictures say. Null when the phone cannot read them. */
    var pictureText: String? = ""
    var picturesRead = 0

    override fun open(uri: String): InputStream = File(uri.removePrefix("test:")).inputStream()
    override fun toPng(uri: String) = png
    override fun textIn(png: ByteArray): String? {
        picturesRead++
        return pictureText
    }

    override fun publish(file: File, name: String): StoredFile {
        beforePublish()
        publishProblem?.let { throw it }
        downloads.mkdirs()
        val target = generateSequence(1) { it + 1 }.map { File(downloads, if (it == 1) name else "$name ($it)") }.first { !it.exists() }
        file.copyTo(target)
        return StoredFile("test:${target.path}", target.name)
    }
}

fun outgoing(file: File, size: Long? = null) = Outgoing.File(SharedFile("test:${file.path}", file.name, null, size))
fun clip(text: String, now: Instant = Instant.EPOCH) = ClipEntry.content(listOf(ClipPart.text(text)), "Phone", now)

/** A core whose answers the test decides. Commands without an answer return null. */
class FakeCore : Core {
    private val listeners = ArrayDeque<CompletableDeferred<JsonElement>>()
    private val events = ArrayDeque<JsonElement>()
    private val answers = mutableMapOf<String, suspend (JsonObject) -> JsonElement>()
    val calls = mutableListOf<JsonObject>()
    val cancelled = mutableListOf<String>()
    var connections = 0
    val servers = mutableListOf<String>()
    /** Holds the attempts to connect while it is not complete. */
    var attempt: CompletableDeferred<Unit>? = null
    var isClosed = false

    fun answer(op: String, value: String = "null") = answer(op) { json(value) }
    fun answer(op: String, value: suspend (JsonObject) -> JsonElement) { answers[op] = value }
    fun fail(op: String, code: String, reason: String? = null) = answer(op) { throw failure(code, reason) }
    fun callsTo(op: String) = calls.filter { (it["op"] as JsonPrimitive).content == op }

    fun emit(name: String, data: String = "{}") {
        val event = json("""{"name":"$name","data":$data}""")
        listeners.removeFirstOrNull()?.complete(event) ?: events.addLast(event)
    }

    override suspend fun connect(server: String, identity: DeviceIdentity, deviceName: String) {
        connections++
        servers += server
        attempt?.await()
    }

    override suspend fun call(request: JsonObject, lane: CoreLane): JsonElement {
        calls += request
        yield()
        when (val op = (request["op"] as JsonPrimitive).content) {
            "next_event" -> return events.removeFirstOrNull() ?: CompletableDeferred<JsonElement>().also(listeners::addLast).await()
            "disconnect" -> while (true) (listeners.removeFirstOrNull() ?: break).completeExceptionally(failure("disconnected"))
            else -> return answers[op]?.invoke(request) ?: if (op == "pending_offers") JsonArray(emptyList()) else JsonNull
        }
        return JsonNull
    }

    override fun cancel(transferId: String) { cancelled += transferId }
    var running = emptyMap<String, RunProgress>()
    override fun progress() = running
    override fun close() { isClosed = true }

    companion object {
        fun failure(code: String, reason: String? = null) = CoreFailure(CoreError(code, "why", reason))
    }
}

/** Whether the text is readable in the file, so it is not encrypted there. */
fun File.holds(text: String) = String(readBytes(), Charsets.ISO_8859_1).contains(String(text.encodeToByteArray(), Charsets.ISO_8859_1))
