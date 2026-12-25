package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.IncomingOffer
import com.sendcopy.domain.Peer
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.TransferDirection
import com.sendcopy.domain.TransferResult
import java.io.File
import java.net.ConnectException
import java.net.ServerSocket
import java.net.Socket
import java.time.Instant
import java.util.concurrent.TimeUnit
import kotlin.random.Random
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Assumptions.assumeTrue

/** Sessions with the real Rust core and a real relay. Run them with `native/android/test.sh`. */
class LiveTest {
    private val folder = TempFolder()
    private val devices = mutableListOf<Device>()
    private lateinit var relay: Relay

    @BeforeTest
    fun start() {
        val binary = System.getenv("SENDCOPY_TEST_BACKEND")
        assumeTrue(!binary.isNullOrEmpty(), "SENDCOPY_TEST_BACKEND is not set.")
        relay = Relay(binary, folder.root).apply { start() }
    }

    @AfterTest
    fun stop() {
        if (::relay.isInitialized) relay.stop()
        folder.close()
    }

    private class Relay(private val binary: String, private val root: File) {
        private val port = ServerSocket(0).use { it.localPort }
        private var process: Process? = null
        val address = "http://127.0.0.1:$port"

        fun start() {
            val builder = ProcessBuilder(binary).directory(root).redirectErrorStream(true).redirectOutput(File(root, "relay.log"))
            builder.environment() += mapOf("HOST" to "127.0.0.1", "PORT" to "$port", "DB_PATH" to File(root, "relay.db").path)
            val started = builder.start()
            process = started
            val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(20)
            while (!answers()) {
                check(started.isAlive && System.nanoTime() < end) { "The relay did not start: ${File(root, "relay.log").readText()}" }
                Thread.sleep(50)
            }
        }

        fun stop() {
            process?.destroyForcibly()?.waitFor()
        }

        private fun answers() = try { Socket("127.0.0.1", port).close(); true } catch (_: ConnectException) { false }
    }

    /** One installation of the app. It keeps its data and secrets when the app starts again. */
    private inner class Device(private val name: String, private val scope: CoroutineScope) {
        private val secrets = MemorySecrets()
        private var jobs = emptyList<Job>()
        lateinit var session: RelaySession
        val notices = mutableListOf<String>()
        val downloads = folder["$name-downloads"]
        val staging get() = folder["$name/staging"].list().orEmpty().toList()
        val transfers get() = session.transfers
        val titles get() = session.history.current.value.entries.map { it.title }
        val isIdle get() = transfers.jobs.value.isEmpty()
        fun peer(other: String): Peer = session.peers.value.single { it.name == other }

        suspend fun start() {
            session = RelaySession.open(SessionOptions(folder[name], name), secrets, TestFiles(downloads), scope)
            val opened = session
            jobs = listOf(
                scope.launch(start = CoroutineStart.UNDISPATCHED) { opened.notices.collect(notices::add) },
                scope.launch { while (true) { opened.tick(); delay(50) } },
            )
            if (!opened.settings.value.autoConnect) opened.connect(relay.address)
            opened.setAppVisible(true)
            wait("$name online") { opened.state.value == ConnectionState.Online }
        }

        suspend fun quit() {
            for (job in jobs) job.cancel()
            session.close()
        }

        suspend fun offer(): IncomingOffer {
            wait("offer") { transfers.offers.value.isNotEmpty() }
            return transfers.offers.value[0]
        }
    }

    private suspend fun wait(what: String, condition: () -> Boolean) = until(what, 30, condition)

    private fun test(body: suspend CoroutineScope.() -> Unit) = runBlocking {
        try {
            body()
        } catch (error: Throwable) {
            println(devices.map { it.notices })
            throw error
        } finally {
            for (device in devices) device.quit()
        }
    }

    private suspend fun CoroutineScope.start(name: String) = Device(name, this).also {
        it.start()
        devices += it
    }

    private suspend fun CoroutineScope.startPair(): Pair<Device, Device> {
        val a = start("a")
        val b = start("b")
        a.session.createGroup()
        enter(b, a)
        wait("devices see each other") { listOf(a, b).all { device -> device.session.peers.value.any { it.isOnline } } }
        return a to b
    }

    /** [new] asks to join, and [member] accepts it. */
    private suspend fun enter(new: Device, member: Device) {
        val group = member.session.pairingCode.value!!
        assertFalse(new.session.joinGroup(group))
        wait("join request") { member.session.joinRequests.value.isNotEmpty() }
        member.session.answerJoin(member.session.joinRequests.value.single(), accept = true)
        wait("membership") { new.session.pairingCode.value == group && new.session.joining.value == null }
    }

    /** They know each other from a code, so a file needs the answer of the receiver. */
    private suspend fun CoroutineScope.startKnownPair(): Pair<Device, Device> {
        val a = start("a")
        val b = start("b")
        a.session.codes.share(clip("hello").outgoing())
        b.session.codes.claim(a.session.codes.share.value!!.code)
        wait("suggestion") { a.session.known.contacts.value.isNotEmpty() && b.session.known.contacts.value.isNotEmpty() && a.isIdle && b.isIdle }
        b.session.known.save(b.session.known.contacts.value.single())
        wait("both know each other") { listOf(a, b).all { device -> device.known?.run { isReachable && isOnline } == true } }
        return a to b
    }
    private val Device.known get() = session.known.devices.value.singleOrNull()

    private fun randomFile(name: String, size: Int) = folder[name].apply { writeBytes(Random.nextBytes(size)) }

    @Test
    fun `Files and clipboard content arrive`() = test {
        val (a, b) = startPair()
        assertEquals("android", a.peer("b").platform)
        // The last one is large enough for a direct connection.
        val files = listOf(randomFile("one.bin", 700_000), randomFile("two.bin", 10), randomFile("three.bin", 6_000_000))
        a.transfers.send(files.map { outgoing(it) }, a.peer("b"))
        // Nobody has to answer in a group.
        wait("three files") { b.titles.size == 3 && a.isIdle && b.isIdle }
        for (file in files) assertContentEquals(file.readBytes(), File(b.downloads, file.name).readBytes())
        for ((device, other) in listOf(a to "b", b to "a")) {
            val recent = device.transfers.recent.value
            assertEquals(files.map { it.name }.toSet(), recent.map { it.title }.toSet())
            assertTrue(recent.all { it.peerName == other && it.result == TransferResult.Done && it.direction == if (device === a) TransferDirection.Send else TransferDirection.Receive })
        }

        val clip = ClipEntry.content(listOf(ClipPart.text("merhaba ✓"), ClipPart(ClipFormat.Html, "<b>merhaba</b>".encodeToByteArray())), "b", Instant.now())
        b.transfers.send(clip.outgoing(), b.peer("a"))
        wait("clipboard") { a.isIdle && b.isIdle && "merhaba ✓" in a.titles }
        assertTrue(a.session.history.current.value.entries[0].hasSameContent(clip))
        wait("work folders deleted") { a.staging.isEmpty() && b.staging.isEmpty() }
    }

    @Test
    fun `Declined and cancelled transfers end on both devices`() = test {
        val (a, b) = startKnownPair()
        a.transfers.send(listOf(outgoing(randomFile("one.bin", 10))), a.known!!.peer)
        b.transfers.reject(b.offer())
        wait("declined") { a.transfers.jobs.value.singleOrNull()?.problem != null }
        a.transfers.retry()
        b.offer()
        a.transfers.cancel(a.transfers.jobs.value.single().id)
        wait("cancelled offer") { a.isIdle && b.transfers.offers.value.isEmpty() }
        assertNull(b.downloads.list())
    }

    @Test
    fun `Transfer continues after the relay and the app restart`() = test {
        val (a, b) = startPair()
        val file = randomFile("big.bin", 40_000_000)
        a.transfers.send(listOf(outgoing(file)), a.peer("b"))
        wait("part of the file") { b.transfers.progress.value.values.any { it.share > 0 && it.share < 1 } }
        b.quit()
        relay.stop()
        wait("outage") { a.session.state.value == ConnectionState.Reconnecting }
        relay.start()
        b.start()
        assertEquals(a.session.pairingCode.value, b.session.pairingCode.value)
        // Nobody has to press Retry, because the transfer is recent.
        wait("whole file") { a.isIdle && b.isIdle }
        assertContentEquals(file.readBytes(), File(b.downloads, "big.bin").readBytes())
        assertEquals(1, b.downloads.list()?.size)
    }

    @Test
    fun `Code works without a group`() = test {
        val a = start("a")
        val b = start("b")
        a.session.codes.share(clip("by code").outgoing())
        b.session.codes.claim(a.session.codes.share.value!!.code)
        wait("clipboard by code") { "by code" in b.titles && a.isIdle && b.isIdle }
        assertNull(a.session.codes.share.value)

        b.session.codes.share(listOf(outgoing(randomFile("file.bin", 300_000))))
        a.session.codes.claim(b.session.codes.share.value!!.code)
        wait("file by code") { "file.bin" in a.titles && b.isIdle }
        assertFailsWith<CoreFailure> { a.session.codes.claim("000000") }
    }

    @Test
    fun `Known device decides how it receives`() = test {
        val (a, b) = startKnownPair()
        val peer = a.known!!.peer
        b.session.known.setRule(b.known!!, DeviceRule.Allow)
        b.session.known.setTag(b.known!!, "Family")
        wait("rule") { a.known?.remoteRule == DeviceRule.Allow && b.known?.tag == "Family" }
        a.transfers.send(listOf(outgoing(randomFile("allowed.bin", 1_000))), peer)
        wait("file without a question") { "allowed.bin" in b.titles && a.isIdle && b.isIdle }

        b.session.known.setRule(b.known!!, DeviceRule.OneTimeCode)
        wait("code only") { a.known?.isReachable == false }
        a.transfers.send(listOf(outgoing(randomFile("refused.bin", 1_000))), peer)
        wait("refusal") { a.transfers.jobs.value.singleOrNull()?.problem != null }
        assertTrue(b.transfers.offers.value.isEmpty())
    }

    @Test
    fun `Copied text and a new name reach the group`() = test {
        val (a, b) = startPair()
        a.session.rename("Pocket")
        wait("new name") { b.session.peers.value.single().name == "Pocket" }
        a.session.changeSettings { it.copy(sharesCopies = true) }
        a.session.remember(SharedContent("copied"))
        wait("text") { "copied" in b.titles }
        assertEquals("Pocket", b.session.history.current.value.entries[0].origin)
        delay(300)
        assertEquals(1, a.titles.size)
    }

    @Test
    fun `Phone returns to its group after a rest`() = test {
        val (a, b) = startPair()
        val group = b.session.pairingCode.value
        b.session.disconnect()
        wait("b offline") { a.session.peers.value.none { it.isOnline } }
        b.session.connect(relay.address)
        assertEquals(group, b.session.pairingCode.value)
        wait("b online") { a.session.peers.value.any { it.isOnline } }
    }

    @Test
    fun `Removed device loses its group`() = test {
        val (a, b) = startPair()
        val old = a.session.pairingCode.value
        a.session.removeDevice(a.peer("b"))
        assertTrue(a.session.peers.value.isEmpty())
        wait("removal") { b.session.pairingCode.value == null && b.notices.any { "no longer in the group" in it } }
        // It can come back with the same code, and a member decides again.
        // The relay makes it sign in again first.
        wait("b online") { b.session.state.value == ConnectionState.Online }
        enter(b, a)
        assertEquals(old, b.session.pairingCode.value)
        a.session.leaveGroup()
        assertNull(a.session.pairingCode.value)
        a.session.createGroup()
        assertNotEquals(old, a.session.pairingCode.value)
    }
}
