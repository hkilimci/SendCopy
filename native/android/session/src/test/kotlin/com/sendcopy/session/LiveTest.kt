package com.sendcopy.session

import com.sendcopy.core.NativeCore
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.Delivery
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.IncomingOffer
import com.sendcopy.domain.MeetingStage
import com.sendcopy.domain.Peer
import com.sendcopy.domain.NoticeContent
import com.sendcopy.domain.PhoneNotice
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
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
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
        val secrets = MemorySecrets()
        private var jobs = emptyList<Job>()
        lateinit var session: RelaySession
        val notices = mutableListOf<String>()
        val downloads = folder["$name-downloads"]
        val staging get() = folder["$name/staging"].list().orEmpty().toList()
        val transfers get() = session.transfers
        val titles get() = session.history.current.value.entries.map { it.title }
        val isIdle get() = transfers.jobs.value.isEmpty()
        val members get() = session.devices.list.value.group?.members.orEmpty()
        val meeting get() = session.meetings.current.value
        val known get() = session.devices.list.value.saved.singleOrNull()
        fun peer(other: String): Peer = members.single { it.name == other }

        suspend fun start() {
            open()
            val opened = session
            if (!opened.settings.value.autoConnect) opened.connect(relay.address)
            opened.setAppVisible(true)
            wait("$name online") { opened.state.value == ConnectionState.Online }
        }

        /** The user does not see the app yet. */
        suspend fun open() {
            session = RelaySession.open(SessionOptions(folder[name], name), secrets, TestFiles(downloads), scope)
            val opened = session
            jobs = listOf(
                scope.launch(start = CoroutineStart.UNDISPATCHED) { opened.notices.collect(notices::add) },
                scope.launch { while (true) { opened.tick(); delay(50) } },
            )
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
        a.session.devices.createGroup()
        scan(b, a)
        return a to b
    }

    /** [new] scans the QR code of [member], and nobody has to answer. */
    private suspend fun scan(new: Device, member: Device) {
        member.session.meetings.showGroupCode()
        new.session.meetings.enter(member.session.meetings.groupCode.value!!.qr)
        seeEachOther(new, member)
        assertNull(member.session.meetings.groupCode.value)
    }

    private suspend fun seeEachOther(a: Device, b: Device) =
        wait("devices see each other") { listOf(a, b).all { device -> device.meeting == null && device.members.any { it.isOnline } } }

    /** The user of [host] types the number that [guest] shows, and the user of [guest] agrees. */
    private suspend fun compareNumbers(guest: Device, host: Device) {
        wait("number") { guest.meeting?.number != null && host.meeting?.stage == MeetingStage.EnterNumber }
        host.session.meetings.enterNumber(guest.meeting!!.number!!)
        assertEquals(true, host.meeting?.isNumberAccepted)
        wait("question") { guest.meeting?.stage == MeetingStage.Confirm }
        guest.session.meetings.confirmNumber()
    }

    /** They know each other from a code, and both saved the other one. */
    private suspend fun CoroutineScope.startKnownPair(): Pair<Device, Device> {
        val a = start("a")
        val b = start("b")
        a.session.codes.share(clip("hello").outgoing())
        b.session.meetings.enter(a.session.codes.share.value!!.code.qr)
        wait("content") { b.titles == listOf("hello") && a.isIdle && b.isIdle }
        for (device in listOf(a, b)) {
            wait("suggestion") { device.session.devices.list.value.contacts.isNotEmpty() }
            device.session.devices.save(device.session.devices.list.value.contacts.single())
        }
        wait("both know each other") { listOf(a, b).all { it.known?.isOnline == true } }
        return a to b
    }

    /** A computer of the group. The phones here cannot be one, so it is the core alone. */
    private inner class Computer : AutoCloseable {
        private val core = NativeCore()
        private val state = folder["computer"]

        init {
            core.connect("""{"server":"${relay.address}","stateDirectory":"${state.path}","deviceName":"Mac","platform":"macos"}""", NativeCore.generateSeed())
        }

        fun call(request: String): JsonElement = json(core.call(request)).let {
            check(it.flag("ok") == true) { it.toString() }
            (it as JsonObject).getValue("value")
        }

        /** The data of the next event with this name. */
        fun event(name: String): JsonElement {
            val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(30)
            while (System.nanoTime() < end) {
                val event = json(core.call("""{"op":"next_event","timeoutMs":1000}""")) as JsonObject
                if (event["value"]?.text("name") == name) return (event.getValue("value") as JsonObject).getValue("data")
            }
            throw AssertionError("No event $name")
        }

        override fun close() = core.close()
    }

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
        wait("group") { b.members.map { it.name } == listOf("a") }
        // Nobody has to press Retry, because the transfer is recent.
        wait("whole file") { a.isIdle && b.isIdle }
        assertContentEquals(file.readBytes(), File(b.downloads, "big.bin").readBytes())
        assertEquals(1, b.downloads.list()?.size)
    }

    @Test
    fun `Typed words need a number and the yes of both users`() = test {
        val a = start("a")
        val b = start("b")
        a.session.devices.createGroup()
        wait("words") { a.session.devices.list.value.group?.pairingCode != null }
        b.session.meetings.enter(a.session.devices.list.value.group!!.pairingCode!!)
        assertEquals(MeetingStage.Waiting, b.meeting?.stage)
        wait("request") { a.session.meetings.requests.value.size == 1 }
        a.session.meetings.open(a.session.meetings.requests.value.single())
        compareNumbers(guest = b, host = a)
        seeEachOther(a, b)
        assertTrue("This phone is now in a group with a." in b.notices, b.notices.toString())
        wait("new member") { a.session.devices.newcomers.value.map { it.name to it.addedBy } == listOf("b" to null) }
        a.session.devices.undoJoin(a.session.devices.newcomers.value.single())
        wait("removal") { b.session.devices.list.value.group == null && "a removed this phone from the group." in b.notices }
    }

    @Test
    fun `Wrong number connects nobody`() = test {
        val a = start("a")
        val b = start("b")
        a.session.devices.createGroup()
        wait("words") { a.session.devices.list.value.group?.pairingCode != null }
        b.session.meetings.enter(a.session.devices.list.value.group!!.pairingCode!!)
        wait("request") { a.session.meetings.requests.value.size == 1 }
        a.session.meetings.open(a.session.meetings.requests.value.single())
        wait("number") { b.meeting?.number != null && a.meeting?.stage == MeetingStage.EnterNumber }
        val wrong = if (b.meeting!!.number == "000000") "000001" else "000000"
        assertFailsWith<CoreFailure> { a.session.meetings.enterNumber(wrong) }
        wait("end") { a.meeting == null && b.meeting == null }
        assertTrue(a.members.isEmpty() && b.session.devices.list.value.group == null)
    }

    @Test
    fun `Code works without a group`() = test {
        val a = start("a")
        val b = start("b")
        a.session.codes.share(clip("by code").outgoing())
        b.session.meetings.enter(a.session.codes.share.value!!.code.qr)
        wait("clipboard by code") { "by code" in b.titles && a.isIdle && b.isIdle }
        assertNull(a.session.codes.share.value)

        // The digits need the number.
        b.session.codes.share(listOf(outgoing(randomFile("file.bin", 300_000))))
        a.session.meetings.enter(b.session.codes.share.value!!.code.code)
        compareNumbers(guest = a, host = b)
        wait("file by code") { "file.bin" in a.titles && b.isIdle }
        assertTrue(b.transfers.offers.value.isEmpty() && a.transfers.offers.value.isEmpty())
        assertFailsWith<CoreFailure> { a.session.meetings.enter("000000") }
        assertNull(a.meeting)
    }

    @Test
    fun `Known device decides how it receives`() = test {
        val (a, b) = startKnownPair()
        a.transfers.send(listOf(outgoing(randomFile("asked.bin", 1_000))), a.known!!.peer)
        b.transfers.accept(b.offer())
        wait("file after the answer") { "asked.bin" in b.titles && a.isIdle && b.isIdle }
        b.session.devices.setRule(b.known!!, DeviceRule.Allow)
        b.session.devices.setTag(b.known!!, "Family")
        assertEquals(DeviceRule.Allow to "Family", b.known!!.let { it.rule to it.tag })
        a.transfers.send(listOf(outgoing(randomFile("allowed.bin", 1_000))), a.known!!.peer)
        wait("file without a question") { "allowed.bin" in b.titles && a.isIdle && b.isIdle }

        b.session.devices.setRule(b.known!!, DeviceRule.Deny)
        wait("code only") { a.known?.isOnline == false }
        a.transfers.send(listOf(outgoing(randomFile("refused.bin", 1_000))), a.known!!.peer)
        wait("refusal") { a.transfers.jobs.value.singleOrNull()?.problem != null }
        assertTrue(b.transfers.offers.value.isEmpty())
    }

    @Test
    fun `Copied text and a new name reach the group`() = test {
        val (a, b) = startPair()
        a.session.rename("Pocket")
        wait("new name") { b.members.single().name == "Pocket" }
        a.session.changeSettings { it.copy(sharesCopies = true) }
        a.session.remember(SharedContent("copied"))
        wait("text") { "copied" in b.titles }
        assertEquals("Pocket", b.session.history.current.value.entries[0].origin)
        wait("receipt") { "Copied text sent to your group." in a.notices }
        assertEquals(1, a.titles.size)
    }

    @Test
    fun `Phone returns to its group after a rest`() = test {
        val (a, b) = startPair()
        b.session.disconnect()
        wait("b offline") { a.members.none { it.isOnline } }
        b.session.connect(relay.address)
        assertEquals("a", b.members.single().name)
        wait("b online") { a.members.any { it.isOnline } }
    }

    @Test
    fun `Removed device loses its group`() = test {
        val (a, b) = startPair()
        val old = a.session.devices.list.value.group!!.pairingCode
        a.session.devices.remove(a.peer("b"))
        assertTrue(a.members.isEmpty())
        wait("removal") { b.session.devices.list.value.group == null && "a removed this phone from the group." in b.notices }
        wait("new words") { a.session.devices.list.value.group?.pairingCode.let { it != null && it != old } }
        scan(b, a)
        a.session.devices.leaveGroup()
        assertNull(a.session.devices.list.value.group)
        wait("alone") { b.members.isEmpty() }
        assertNotNull(b.session.devices.list.value.group)
    }

    @Test
    fun `Lost seed starts a new device only after the yes of the user`() = test {
        val (a, b) = startPair()
        b.quit()
        b.secrets.values["device-seed"] = ByteArray(32)
        b.open()
        b.session.setAppVisible(true)
        wait("question") { b.session.isDamaged.value }
        assertEquals(1, a.members.size)
        b.session.startAgain()
        assertEquals(ConnectionState.Online, b.session.state.value)
        assertNull(b.session.devices.list.value.group)
    }

    @Test
    fun `Verification code reaches the computer that wants it`() = test {
        val phone = start("a")
        phone.session.devices.createGroup()
        phone.session.meetings.showGroupCode()
        Computer().use { mac ->
            withContext(Dispatchers.IO) { mac.call("""{"op":"enter_code","code":"${phone.session.meetings.groupCode.value!!.qr}"}""") }
            wait("computer") { phone.members.any { it.isOnline && it.isComputer } }
            val id = phone.members.single().id
            phone.session.changeSettings { it.copy(sendsCodes = true, codeReceivers = setOf(id)) }
            // Nobody sees the app now, so the code has to connect it first.
            phone.quit()
            phone.open()
            withContext(Dispatchers.IO) {
                val devices = mac.call("""{"op":"devices"}""") as JsonObject
                val member = devices.getValue("group").list("members")!!.single().text("deviceId")
                mac.call("""{"op":"allow_codes","deviceId":"$member","allow":true}""")
            }
            assertEquals(ConnectionState.Disconnected, phone.session.state.value)
            val text = "Doğrulama kodunuz: 571946. Kimseyle paylaşmayın."
            phone.session.autoSend.take(PhoneNotice("1", "sms") { NoticeContent("Banka", text) }, setOf("sms"), "Mesajlar")
            val code = withContext(Dispatchers.IO) { mac.event("code") }
            assertEquals(listOf("571946", "Banka", "Mesajlar", "a"), listOf("code", "source", "app", "deviceName").map(code::text))
            assertEquals(listOf(TestAnswer("Mac", Delivery.Received)), phone.session.autoSend.test())
        }
    }
}
