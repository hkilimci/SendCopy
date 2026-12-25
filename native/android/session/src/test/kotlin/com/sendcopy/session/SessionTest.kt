package com.sendcopy.session

import com.sendcopy.domain.BackgroundWork
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipKind
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.JoinRequest
import com.sendcopy.domain.KnownDevice
import com.sendcopy.domain.Peer
import com.sendcopy.domain.RelayAddress
import com.sendcopy.domain.RelayUsage
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.TransferDirection
import com.sendcopy.domain.TransferJob
import com.sendcopy.domain.TransferResult
import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.time.Duration
import java.time.Instant
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import kotlinx.serialization.json.JsonElement

/** Behaviour of the session with a core whose answers and failures the test decides. */
class SessionTest {
    private val server = "https://relay.example"
    private val mac = Peer("mac", "Mac", "macos", true)

    private val folder = TempFolder()
    private val downloads = folder["Download"]
    private val files = TestFiles(downloads)
    private val secrets = MemorySecrets()
    private val clock = TestClock()
    private var core = FakeCore()
    private val notices = mutableListOf<String>()
    private val sessions = mutableListOf<RelaySession>()
    private val collectors = mutableListOf<Job>()

    @AfterTest
    fun clean() = folder.close()

    /** `runBlocking` has one thread with a queue, like the main thread of the app. */
    private fun test(body: suspend CoroutineScope.() -> Unit) = runBlocking {
        try {
            body()
        } finally {
            for (session in sessions) runCatching { session.close() }
            for (collector in collectors) collector.cancel()
        }
    }

    private suspend fun CoroutineScope.open(isVisible: Boolean = true): RelaySession {
        val session = RelaySession.open(SessionOptions(folder["data"], "Phone"), secrets, files, this, core, clock) { ByteArray(32) }
        sessions += session
        collectors += launch(start = CoroutineStart.UNDISPATCHED) { session.notices.collect(notices::add) }
        if (isVisible) session.setAppVisible(true)
        return session
    }

    private suspend fun CoroutineScope.connect() = open().also { it.connect(server) }

    private suspend fun RelaySession.quit() {
        close()
        sessions -= this
    }

    private fun file(name: String, text: String = "abc") = folder[name].apply { writeText(text) }
    private fun offer(id: Int, name: String = "a.txt", sender: String = "mac", route: String = "paired") =
        """{"transferId":"${uuid(id)}","fileName":"$name","fileSize":3,"senderDeviceId":"$sender","senderDeviceName":"Mac","route":"$route"}"""
    private fun uuid(id: Int) = "00000000-0000-0000-0000-00000000000$id"

    /** Lets a receive command save the file, as the core does. */
    private fun receiveFiles(confirmation: String = "confirmed") = core.answer("receive_resumable_file") {
        File(it.text("destination")!!).writeText("abc")
        json("""{"confirmation":"$confirmation"}""")
    }

    private fun listOffers(vararg offers: String) {
        core.answer("pending_offers", offers.joinToString(",", "[", "]"))
        core.emit("transfer-v2-offers")
    }

    private suspend fun RelaySession.receive(offer: String, all: Boolean = false) {
        listOffers(offer)
        until("offer") { transfers.offers.value.size == 1 }
        transfers.accept(transfers.offers.value[0], all)
    }

    private fun workFolders() = folder["data/staging"].list().orEmpty().toList()
    private val RelaySession.titles get() = history.current.value.entries.map { it.title }

    @Test
    fun `The relay of SendCopy keeps its saved name at its new address`() = test {
        secrets.values["pairing:${RelayAddress.SENDCOPY}"] = "one two".encodeToByteArray()
        val session = open().also { it.connect(RelayAddress.SENDCOPY_NOW) }
        assertEquals(listOf(RelayAddress.SENDCOPY_NOW), core.servers.toList())
        assertEquals(RelayAddress.SENDCOPY, session.settings.value.server)
        assertEquals("one two", session.pairingCode.value)
    }

    @Test
    fun `Group returns after a restart`() = test {
        core.answer("generate_pairing_code", """{"pairingCode":"one two"}""")
        var session = connect()
        session.createGroup()
        assertEquals("one two", session.pairingCode.value)
        // Nobody joins without the yes of a member.
        assertEquals(json("true"), core.callsTo("generate_pairing_code").single()["approval"])
        assertTrue(core.callsTo("open_pairing").isEmpty())
        session.quit()

        core = FakeCore()
        session = open()
        until("automatic connection") { session.state.value == ConnectionState.Online }
        assertEquals("one two", session.pairingCode.value)
        assertEquals(listOf("one two"), core.callsTo("reattach").map { it.text("pairingCode") })
    }

    @Test
    fun `Lost membership is forgotten`() = test {
        val session = connect()
        session.joinGroup(" One Two ")
        core.emit("devices-updated", """{"devices":[{"deviceId":"mac","deviceName":"Mac","platform":"macos","isConnected":true}]}""")
        until("device list") { session.peers.value == listOf(mac) }
        core.emit("core-offline")
        until("offline") { session.state.value == ConnectionState.Reconnecting }
        assertEquals("one two" to 0, session.pairingCode.value to session.peers.value.size)
        core.emit("core-resync", """{"cause":"reconnected","membership":"lost"}""")
        until("group forgotten") { session.state.value == ConnectionState.Online && "pairing:$server" !in secrets.values }
        assertNull(session.pairingCode.value)
        until("notice") { notices.any { "no longer in the group" in it } }
    }

    @Test
    fun `Phone joins when a member accepts it`() = test {
        core.fail("pair", "rejected", "approval_required")
        core.answer("join_state", """{"state":"pending"}""")
        val session = connect()
        assertFalse(session.joinGroup(" One Two "))
        assertEquals("one two" to null, session.joining.value to session.pairingCode.value)
        core.emit("join-answered", """{"pairingCode":"one two","accepted":true}""")
        until("check") { core.callsTo("join_state").isNotEmpty() }
        assertEquals("one two", session.joining.value)

        // The event can get lost, so the phone also asks from time to time.
        core.answer("pair")
        core.answer("join_state", """{"state":"approved"}""")
        clock.now += Duration.ofSeconds(30)
        session.tick()
        until("group") { session.pairingCode.value == "one two" && session.joining.value == null }
        until("notice") { "This phone joined the group." in notices }
        assertTrue("pairing:$server" in secrets.values)
    }

    @Test
    fun `Phone waits for a member also while it is hidden`() = test {
        core.fail("pair", "rejected", "approval_required")
        core.answer("join_state", """{"state":"pending"}""")
        val session = connect()
        session.joinGroup("one two")
        session.setAppVisible(false)
        clock.now += Duration.ofMinutes(9)
        session.tick()
        delay(20)
        assertEquals(setOf(BackgroundWork.Joining), session.need.value.work)
        assertEquals(ConnectionState.Online, session.state.value)
        clock.now += Duration.ofMinutes(1)
        session.tick()
        assertFalse(session.need.value.isConnectionNeeded)
        clock.now += Duration.ofSeconds(30)
        session.tick()
        until("rest") { session.state.value == ConnectionState.Disconnected }

        // The answer came meanwhile. The user opens the app again.
        core.answer("pair")
        core.answer("join_state", """{"state":"approved"}""")
        session.setAppVisible(true)
        until("connection") { session.state.value == ConnectionState.Online }
        session.tick()
        until("group") { session.pairingCode.value == "one two" }
    }

    @Test
    fun `Request survives a restart`() = test {
        core.fail("pair", "rejected", "approval_required")
        val first = connect()
        first.joinGroup("one two")
        first.quit()

        core = FakeCore()
        core.answer("join_state", """{"state":"approved"}""")
        val session = open()
        session.tick()
        until("connection") { session.state.value == ConnectionState.Online }
        assertEquals("one two", session.joining.value)
        session.tick()
        until("group") { session.pairingCode.value == "one two" && session.joining.value == null }
        until("saved") { "joining:$server" !in secrets.values && "pairing:$server" in secrets.values }
    }

    @Test
    fun `Accepted phone gives up when the group is full`() = test {
        core.fail("pair", "rejected", "approval_required")
        val session = connect()
        session.joinGroup("one two")
        // A failure that can pass does not end the request.
        core.fail("pair", "rejected", "storage")
        core.answer("join_state", """{"state":"approved"}""")
        core.emit("join-answered", """{"pairingCode":"one two","accepted":true}""")
        until("first notice") { "why" in notices }
        delay(20)
        assertEquals("one two", session.joining.value)
        core.fail("pair", "rejected", "rejected")
        core.emit("join-answered", """{"pairingCode":"one two","accepted":true}""")
        until("end") { session.joining.value == null && core.callsTo("cancel_join").size == 1 }
        val attempts = core.callsTo("pair").size
        clock.now += Duration.ofMinutes(1)
        session.tick()
        delay(20)
        assertEquals(attempts, core.callsTo("pair").size)
        assertTrue("joining:$server" !in secrets.values)
    }

    @Test
    fun `Refused or cancelled request ends the waiting`() = test {
        core.fail("pair", "rejected", "approval_required")
        val session = connect()
        session.joinGroup("one two")
        core.answer("join_state", """{"state":"none"}""")
        core.emit("join-answered", """{"pairingCode":"one two","accepted":false}""")
        until("refusal") { session.joining.value == null && notices.any { "did not accept" in it } }
        session.joinGroup("one two")
        session.cancelJoin()
        assertNull(session.joining.value)
        assertEquals(1, core.callsTo("cancel_join").size)
    }

    @Test
    fun `Member sees and answers join requests`() = test {
        val session = connect()
        session.joinGroup("one two")
        core.answer("join_requests", """[{"deviceId":"pc","deviceName":"PC","platform":"windows","fingerprint":"x"}]""")
        core.emit("join-requests-changed")
        until("request") { session.joinRequests.value == listOf(JoinRequest("pc", "PC", "windows")) }
        core.answer("join_requests", "[]")
        session.answerJoin(session.joinRequests.value[0], accept = true)
        assertTrue(session.joinRequests.value.isEmpty())
        val answer = core.callsTo("answer_join").single()
        assertEquals("pc" to json("true"), answer.text("deviceId") to answer["accept"])
    }

    @Test
    fun `Text in pictures becomes searchable`() = test {
        fun picture(byte: Byte) = ClipEntry.content(listOf(ClipPart(ClipFormat.Png, byteArrayOf(byte))), "Mac", clock.instant())
        fun RelaySession.found(text: String) = history.current.value.view(search = text).size
        files.pictureText = null
        var session = open()
        session.history.add(picture(1))
        session.history.add(picture(2))
        until("try") { files.picturesRead == 1 }
        // Nothing works without the reader of Android, so the others wait too.
        repeat(5) { yield() }
        assertEquals(1, files.picturesRead)

        files.pictureText = "Fatura"
        session.setAppVisible(true)
        until("text") { session.found("fatura") == 2 }
        session.history.add(picture(1))
        assertEquals(2, session.found("fatura"))
        session.quit()

        session = open()
        assertEquals(2, session.found("fatura"))
        assertEquals(3, files.picturesRead)
    }

    @Test
    fun `Group files arrive without a question`() = test {
        receiveFiles()
        val session = connect()
        listOffers(offer(1).dropLast(1) + ""","needsApproval":false}""", offer(2, "b.txt", route = "known").dropLast(1) + ""","needsApproval":true}""")
        until("group file") { "a.txt" in session.titles }
        assertEquals(listOf("b.txt"), session.transfers.offers.value.map { it.fileName })
    }

    @Test
    fun `Known device is saved, changed and used`() = test {
        core.answer("contacts", """[{"deviceId":"pc","deviceName":"PC","platform":"windows","fingerprint":"abc","metAt":"1"}]""")
        val session = connect()
        until("contact") { session.known.contacts.value.size == 1 }
        core.answer("contacts", "[]")
        core.answer("known_devices", """[{"knownDeviceId":"pc","knownDeviceName":"PC","knownDevicePlatform":"windows","action":"ask","remoteAction":"allow","tag":"Work","isConnected":true}]""")
        session.known.save(session.known.contacts.value[0])
        val added = core.callsTo("add_known_device").single()
        assertEquals(listOf("abc", "ask"), listOf(added.text("fingerprint"), added.text("action")))
        until("list") { session.known.devices.value.size == 1 && session.known.contacts.value.isEmpty() }
        val pc = session.known.devices.value[0]
        assertEquals(KnownDevice("pc", "PC", "windows", true, DeviceRule.Ask, DeviceRule.Allow, "Work"), pc)

        session.known.setRule(pc, DeviceRule.OneTimeCode)
        session.known.setTag(pc, " Family ")
        assertEquals(listOf("oneTimeCode" to null, null to "Family"), core.callsTo("update_known_device").map { it.text("action") to it.text("tag") })

        session.transfers.send(listOf(outgoing(file("a.txt"))), pc.peer)
        until("sent") { core.callsTo("send_resumable_file").isNotEmpty() }
        assertEquals("known", core.callsTo("send_resumable_file").single().text("route"))
        core.emit("core-offline")
        until("offline") { session.known.devices.value.isEmpty() }
    }

    @Test
    fun `Copied text reaches the group only when the user wants that`() = test {
        val session = connect()
        session.joinGroup("one two")
        core.emit("devices-updated", """{"devices":[{"deviceId":"mac","deviceName":"Mac","platform":"macos","isConnected":true}]}""")
        until("device list") { session.peers.value.size == 1 }
        session.remember(SharedContent("off"))
        session.changeSettings { it.copy(sharesCopies = true) }
        session.remember(SharedContent("secret", isSensitive = true))
        session.remember(SharedContent("hello"))
        session.remember(SharedContent("hello"))
        core.emit("clipboard-update", """{"text":"from Mac","from":{"deviceName":"Mac"}}""")
        until("received") { "from Mac" in session.titles }
        // The text of the group does not go back to it.
        session.remember(SharedContent("from Mac"))
        delay(20)
        assertEquals(listOf("hello"), core.callsTo("send_text_to_group").map { it.text("text") })
    }

    @Test
    fun `Copied text waits a moment for the connection`() = test {
        val session = open()
        session.changeSettings { it.copy(sharesCopies = true) }
        session.remember(SharedContent("hello"))
        session.connect(server)
        session.joinGroup("one two")
        assertTrue(core.callsTo("send_text_to_group").isEmpty())
        val list = """{"devices":[{"deviceId":"mac","deviceName":"Mac","platform":"macos","isConnected":true}]}"""
        core.emit("devices-updated", list)
        until("sent") { core.callsTo("send_text_to_group").size == 1 }
        core.emit("devices-updated", """{"devices":[]}""")
        until("alone") { session.peers.value.isEmpty() }
        session.remember(SharedContent("too old"))
        clock.now += Duration.ofMinutes(1)
        core.emit("devices-updated", list)
        until("back") { session.peers.value.size == 1 }
        delay(20)
        assertEquals(1, core.callsTo("send_text_to_group").size)

        // It never arrived, so the user can copy it again. The same holds after a failure.
        core.fail("send_text_to_group", "timeout")
        session.remember(SharedContent("too old"))
        until("failure") { "why" in notices }
        core.answer("send_text_to_group")
        session.remember(SharedContent("too old"))
        until("sent again") { core.callsTo("send_text_to_group").size == 3 }
    }

    @Test
    fun `Received text is copied unless the user turned that off`() = test {
        val session = connect()
        val copied = mutableListOf<String>()
        collectors += launch(start = CoroutineStart.UNDISPATCHED) { session.toCopy.collect { copied += it.title } }
        core.emit("clipboard-update", """{"text":"one","from":{"deviceName":"Mac"}}""")
        until("copied") { copied == listOf("one") }
        session.changeSettings { it.copy(copiesReceived = false) }
        core.emit("clipboard-update", """{"text":"two","from":{"deviceName":"Mac"}}""")
        until("received") { "two" in session.titles }
        delay(20)
        assertEquals(listOf("one"), copied)
    }

    @Test
    fun `New name reaches the relay and survives a restart`() = test {
        val session = connect()
        session.rename(" Pocket ")
        assertEquals("Pocket", core.callsTo("update_device_info").single().text("deviceName"))
        session.quit()
        val next = open(isVisible = false)
        assertEquals("Pocket", next.deviceName)
        next.rename("")
        assertEquals("Phone", next.deviceName)
    }

    @Test
    fun `New name follows after a lost connection`() = test {
        val session = connect()
        core.emit("core-offline")
        until("offline") { session.state.value == ConnectionState.Reconnecting }
        session.rename("Pocket")
        assertTrue(core.callsTo("update_device_info").isEmpty())
        core.emit("core-resync", """{"cause":"reconnected"}""")
        until("name") { core.callsTo("update_device_info").singleOrNull()?.text("deviceName") == "Pocket" }
        core.emit("core-resync", """{"cause":"reconnected"}""")
        delay(20)
        assertEquals(1, core.callsTo("update_device_info").size)
    }

    @Test
    fun `Failed return to the group is tried again`() = test {
        secrets.write("pairing:$server", "one two".encodeToByteArray())
        core.fail("reattach", "timeout")
        val session = open()
        assertFailsWith<CoreFailure> { session.connect(server) }
        assertEquals(ConnectionState.Disconnected, session.state.value)
        session.tick()
        delay(20)
        assertEquals(1, core.connections)
        for (attempt in 2..4) {
            clock.now += Duration.ofSeconds(10)
            session.tick()
            until("attempt $attempt") { core.connections == attempt && session.state.value == ConnectionState.Disconnected }
        }
        delay(20)
        assertEquals(1, notices.size)
        core.answer("reattach")
        clock.now += Duration.ofSeconds(10)
        session.tick()
        until("connected with group") { session.state.value == ConnectionState.Online && session.pairingCode.value == "one two" }
    }

    @Test
    fun `Disconnecting ends an attempt to connect`() = test {
        secrets.write("pairing:$server", "one two".encodeToByteArray())
        val attempt = CompletableDeferred<Unit>()
        core.attempt = attempt
        val session = open()
        val connecting = async { runCatching { session.connect(server) } }
        until("attempt") { session.state.value == ConnectionState.Connecting }
        session.disconnect()
        assertEquals(ConnectionState.Disconnected to false, session.state.value to session.settings.value.autoConnect)
        val before = core.callsTo("disconnect").size
        attempt.complete(Unit)
        assertTrue(connecting.await().exceptionOrNull() is SessionException)
        // The core is connected now, so it must be told again.
        assertEquals(before + 1 to 0, core.callsTo("disconnect").size to core.callsTo("reattach").size)
        assertEquals(ConnectionState.Disconnected to false, session.state.value to session.settings.value.autoConnect)
    }

    @Test
    fun `Lost events lead to a new connection when the group does not answer`() = test {
        val session = connect()
        session.joinGroup("one two")
        core.fail("reattach", "rejected", "storage")
        core.emit("core-resync", """{"cause":"overflow","membership":"kept"}""")
        until("disconnected") { session.state.value == ConnectionState.Disconnected }
        core.answer("reattach")
        clock.now += Duration.ofSeconds(10)
        session.tick()
        until("connected with group") { session.state.value == ConnectionState.Online && session.pairingCode.value == "one two" }
    }

    @Test
    fun `Transfer of another relay does not hold the service`() = test {
        core.fail("send_resumable_file", "disconnected")
        val session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("interruption") { session.transfers.running.value.isEmpty() && session.transfers.jobs.value.size == 1 }
        session.connect("https://other.example")
        session.setAppVisible(false)
        assertEquals(emptySet<BackgroundWork>() to 1, session.need.value.work to session.transfers.jobs.value.size)
    }

    @Test
    fun `Disconnecting stops automatic connections`() = test {
        val session = connect()
        session.disconnect()
        clock.now += Duration.ofMinutes(1)
        session.tick()
        open().tick()
        delay(50)
        assertEquals(1 to ConnectionState.Disconnected, core.connections to session.state.value)
        assertFailsWith<SessionException> { session.transfers.send(listOf(outgoing(file("a.txt"))), mac) }
        assertTrue(workFolders().isEmpty())
    }

    @Test
    fun `Phone rests while nobody needs it and returns with the user`() = test {
        val session = connect()
        session.joinGroup("one two")
        session.setAppVisible(false)
        clock.now += Duration.ofSeconds(29)
        session.tick()
        delay(20)
        assertEquals(ConnectionState.Online, session.state.value)
        clock.now += Duration.ofSeconds(1)
        session.tick()
        until("rest") { session.state.value == ConnectionState.Disconnected }
        clock.now += Duration.ofHours(1)
        session.tick()
        delay(20)
        assertEquals(1, core.connections)

        session.setAppVisible(true)
        until("return") { session.state.value == ConnectionState.Online && session.pairingCode.value == "one two" }
        assertTrue(session.settings.value.autoConnect)
    }

    @Test
    fun `Stay reachable connects also from the background`() = test {
        val first = connect()
        first.joinGroup("one two")
        first.changeSettings { it.copy(staysReachable = true) }
        first.quit()

        core = FakeCore()
        val session = open(isVisible = false)
        session.tick()
        assertEquals(setOf(BackgroundWork.StayReachable), session.need.value.work)
        until("connection") { session.state.value == ConnectionState.Online }
        clock.now += Duration.ofHours(1)
        session.tick()
        delay(20)
        assertEquals(ConnectionState.Online, session.state.value)
        session.leaveGroup()
        session.tick()
        assertFalse(session.need.value.isServiceNeeded)
    }

    @Test
    fun `Known device is enough to stay reachable`() = test {
        fun list(action: String) = """[{"knownDeviceId":"pc","knownDeviceName":"PC","knownDevicePlatform":"windows","isConnected":false,"action":"$action"}]"""
        core.answer("known_devices", list("ask"))
        val first = connect()
        until("list") { first.settings.value.hasKnownSenders }
        first.changeSettings { it.copy(staysReachable = true) }
        first.quit()

        core = FakeCore()
        core.answer("known_devices", list("oneTimeCode"))
        val session = open(isVisible = false)
        session.tick()
        assertEquals(setOf(BackgroundWork.StayReachable), session.need.value.work)
        until("connection") { session.state.value == ConnectionState.Online }
        // Now nobody can send without a new code.
        until("new list") { !session.settings.value.hasKnownSenders }
        session.tick()
        assertFalse(session.need.value.isConnectionNeeded)
    }

    @Test
    fun `Running transfer keeps the connection`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_resumable_file") { answer.await() }
        val session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        session.setAppVisible(false)
        assertTrue(session.need.value.isServiceNeeded)
        clock.now += Duration.ofHours(2)
        session.tick()
        delay(20)
        assertEquals(ConnectionState.Online, session.state.value)
        answer.complete(json("null"))
        until("sent") { session.transfers.jobs.value.isEmpty() }
        session.tick()
        assertFalse(session.need.value.isServiceNeeded)
    }

    @Test
    fun `Action finishes when its screen goes away`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("pair") { answer.await() }
        val session = connect()
        val screen = launch { session.joinGroup("one two") }
        until("request") { core.callsTo("pair").isNotEmpty() }
        screen.cancel()
        answer.complete(json("null"))
        until("group") { session.pairingCode.value == "one two" && "pairing:$server" in secrets.values }
    }

    @Test
    fun `Settings survive when the app closes at once`() = test {
        connect().quit()
        val settings = open(isVisible = false).settings.value
        assertEquals(server to true, settings.server to settings.autoConnect)
    }

    @Test
    fun `Stopped transfer does not block the others`() = test {
        val session = connect()
        core.answer("send_resumable_file") { if (it.text("name") == "a.txt") throw FakeCore.failure("rejected", "declined") else json("null") }
        session.transfers.send(listOf(outgoing(file("a.txt")), outgoing(file("b.txt"))), mac)
        until("second file") { "Mac received b.txt." in notices }
        val stopped = session.transfers.jobs.value.single()
        assertEquals("a.txt" to "why", stopped.name to stopped.problem)
        assertNotEquals(core.callsTo("send_resumable_file").first().text("transferId"), stopped.id)

        core.answer("send_resumable_file")
        session.transfers.retry()
        until("retry") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        assertEquals(stopped.id, core.callsTo("send_resumable_file").last().text("transferId"))
    }

    @Test
    fun `Finished transfers stay in a list of their own`() = test {
        core.answer("send_resumable_file") { if (it.text("name") == "b.txt") throw FakeCore.failure("integrity") else json("null") }
        var session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("end") { session.transfers.recent.value.size == 1 }
        val sent = session.transfers.recent.value.single()
        assertEquals(listOf(TransferDirection.Send, "a.txt", "Mac", clock.now, TransferResult.Done, null), listOf(sent.direction, sent.title, sent.peerName, sent.ended, sent.result, sent.note))

        session.transfers.send(listOf(outgoing(file("b.txt"))), mac)
        until("problem") { session.transfers.jobs.value.singleOrNull()?.problem != null }
        assertEquals(1, session.transfers.recent.value.size, "A stopped transfer is not over.")
        session.transfers.discard(session.transfers.jobs.value.map { it.id }.toSet())
        assertEquals(listOf("b.txt" to TransferResult.Failed, "a.txt" to TransferResult.Done), session.transfers.recent.value.map { it.title to it.result })
        val list = session.transfers.recent.value
        session.quit()

        assertTrue(folder.root.walk().filter { it.isFile }.none { it.holds("b.txt") })
        session = open()
        assertEquals(list, session.transfers.recent.value)
        session.transfers.clearRecent()
        session.quit()
        assertTrue(open().also { assertTrue(it.transfers.recent.value.isEmpty()) }.transfers.jobs.value.isEmpty())
    }

    @Test
    fun `File is sent from a private copy`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_resumable_file") { answer.await() }
        val session = connect()
        val original = file("a.txt")
        session.transfers.send(listOf(outgoing(original)), mac)
        // The other app takes its file back.
        original.delete()
        until("start") { core.callsTo("send_resumable_file").isNotEmpty() }
        assertEquals("abc", File(core.callsTo("send_resumable_file").single().text("path")!!).readText())
        answer.complete(json("null"))
        until("cleaned up") { workFolders().isEmpty() }
    }

    @Test
    fun `Nothing is sent when one file cannot be sent`() = test {
        val session = connect()
        for (bad in listOf(outgoing(file("empty", "")), outgoing(file("huge"), size = Long.MAX_VALUE), outgoing(folder["missing"]))) {
            assertFailsWith<SessionException> { session.transfers.send(listOf(outgoing(file("a.txt")), bad), mac) }
        }
        assertTrue(session.transfers.jobs.value.isEmpty() && workFolders().isEmpty())
        assertFalse(session.transfers.isPreparing.value)
        assertTrue(core.callsTo("send_resumable_file").isEmpty())
    }

    @Test
    fun `Unsaved transfer never reaches the relay`() = test {
        val session = connect()
        // A folder in place of the temporary file makes the list impossible to save.
        folder["data/transfers.enc.tmp"].mkdirs()
        assertFailsWith<IOException> { session.transfers.send(listOf(outgoing(file("a.txt"))), mac) }
        assertTrue(session.transfers.jobs.value.isEmpty() && workFolders().isEmpty())
        session.tick()
        delay(20)
        assertTrue(core.callsTo("send_resumable_file").isEmpty())
    }

    @Test
    fun `Recent transfer continues by itself after a restart, an old one asks`() = test {
        core.fail("send_resumable_file", "disconnected")
        var session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("interruption") { session.transfers.running.value.isEmpty() }
        val id = session.transfers.jobs.value.single().id
        session.quit()

        core = FakeCore().apply { fail("send_resumable_file", "disconnected") }
        session = open()
        until("same ID") { core.callsTo("send_resumable_file").map { it.text("transferId") } == listOf(id) }
        until("interruption") { session.transfers.running.value.isEmpty() }
        session.quit()

        clock.now += Duration.ofHours(1)
        core = FakeCore()
        session = open()
        until("connection") { session.state.value == ConnectionState.Online }
        delay(20)
        assertNotNull(session.transfers.jobs.value.single().problem)
        assertTrue(core.callsTo("send_resumable_file").isEmpty())
        session.transfers.retry(setOf(id))
        until("retry") { session.transfers.jobs.value.isEmpty() }
        assertEquals(id, core.callsTo("send_resumable_file").single().text("transferId"))
    }

    @Test
    fun `Outage pauses new attempts for a moment`() = test {
        core.fail("send_resumable_file", "transport")
        val session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("failure") { core.callsTo("send_resumable_file").isNotEmpty() && session.transfers.running.value.isEmpty() }
        core.answer("send_resumable_file")
        session.tick()
        delay(20)
        assertEquals(1, session.transfers.jobs.value.size)
        clock.now += Duration.ofSeconds(5)
        session.tick()
        until("next attempt") { session.transfers.jobs.value.isEmpty() }
    }

    @Test
    fun `Withdrawn offer disappears and an unknown one does not hide the others`() = test {
        val session = connect()
        listOffers(offer(1), offer(2, route = "new-route"), offer(3))
        until("offers") { session.transfers.offers.value.map { it.transferId } == listOf(uuid(1), uuid(3)) }
        listOffers()
        until("withdrawn offers") { session.transfers.offers.value.isEmpty() }
    }

    @Test
    fun `Received file moves to the Downloads folder and enters the history`() = test {
        receiveFiles()
        val session = connect()
        session.receive(offer(1, "../.nomedia"))
        until("received") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        assertEquals(listOf("_.nomedia"), downloads.list()?.toList())
        assertEquals(listOf("_.nomedia"), session.history.current.value.entries.single().files.map { it.name })
        // The offer reaches the core exactly as it came.
        assertEquals(json(offer(1, "../.nomedia")), core.callsTo("receive_resumable_file").single()["offer"])
    }

    @Test
    fun `Second tap does not accept twice`() = test {
        receiveFiles()
        val session = connect()
        listOffers(offer(1))
        until("offer") { session.transfers.offers.value.size == 1 }
        val offer = session.transfers.offers.value[0]
        val first = launch { session.transfers.accept(offer) }
        val second = launch { session.transfers.accept(offer) }
        first.join()
        second.join()
        until("received") { session.transfers.jobs.value.isEmpty() }
        assertEquals(1, core.callsTo("receive_resumable_file").size)
    }

    @Test
    fun `Unconfirmed file is stored only once and kept until the sender knows`() = test {
        receiveFiles("saved_unconfirmed")
        val session = connect()
        session.receive(offer(1))
        until("saved without confirmation") { session.transfers.jobs.value.singleOrNull()?.let { it.isSaved && it.problem != null } == true }
        // The core looks for the file when it repeats the confirmation.
        assertTrue(File(session.transfers.jobs.value.single().path).exists())
        receiveFiles()
        session.history.clear()
        session.transfers.retry()
        until("confirmation") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        assertTrue(session.titles.isEmpty())
        assertEquals(1, downloads.list()?.size)
    }

    @Test
    fun `Saved file of a closed transfer is kept`() = test {
        receiveFiles("saved_closed")
        val session = connect()
        session.receive(offer(1))
        until("the end") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        assertEquals(1, session.titles.size)
        assertEquals(1, downloads.list()?.size)
    }

    @Test
    fun `File that cannot be stored waits for another attempt`() = test {
        receiveFiles()
        files.publishProblem = IOException("No space left")
        val session = connect()
        session.receive(offer(1))
        until("failure") { session.transfers.jobs.value.singleOrNull()?.problem == "No space left" }
        files.publishProblem = null
        // The file reaches the Downloads folder, but the history cannot be written.
        folder["data/entries"].writeText("")
        session.transfers.retry()
        until("second failure") { session.transfers.jobs.value.singleOrNull()?.let { it.stored != null && it.problem != null } == true }
        folder["data/entries"].delete()
        session.transfers.retry()
        until("stored") { session.transfers.jobs.value.isEmpty() }
        assertEquals(1 to 1, downloads.list()?.size to session.titles.size)
    }

    @Test
    fun `Receive all covers files but not clipboard content`() = test {
        receiveFiles()
        val session = connect()
        session.receive(offer(1), all = true)
        until("first file") { session.transfers.jobs.value.isEmpty() }
        listOffers(offer(2, "b.txt"), offer(3, TransferJob.BUNDLE_NAME), offer(4, "c.txt", "laptop"))
        until("second file") { session.titles.size == 2 }
        assertEquals(listOf(uuid(3), uuid(4)), session.transfers.offers.value.map { it.transferId })
    }

    @Test
    fun `Receive all ends when its file cannot be accepted`() = test {
        receiveFiles()
        val session = connect()
        session.receive(offer(1), all = true)
        until("first file") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        val blocked = folder["data/transfers.enc.tmp"].apply { mkdirs() }
        listOffers(offer(2, "b.txt"))
        until("failure") { session.transfers.offers.value.size == 1 && notices.size > 1 }
        blocked.delete()
        clock.now += Duration.ofHours(1)
        listOffers(offer(3, "c.txt"))
        until("question for the next file") { session.transfers.offers.value.map { it.transferId } == listOf(uuid(3)) }
        assertTrue(session.transfers.jobs.value.isEmpty())
    }

    @Test
    fun `Discarding ends the transfer for both devices`() = test {
        core.fail("receive_resumable_file", "io")
        val session = connect()
        session.receive(offer(1))
        until("failure") { session.transfers.jobs.value.singleOrNull()?.problem != null }
        session.transfers.cancel(uuid(1))
        until("relay informed") { core.callsTo("discard_resumable").map { it.text("transferId") } == listOf(uuid(1)) }
        until("cleaned up") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
    }

    @Test
    fun `Running transfer is cancelled through the core`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_resumable_file") { answer.await() }
        val session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        val id = session.transfers.jobs.value.single().id
        session.transfers.discard(setOf(id))
        session.transfers.cancel(id)
        assertEquals(listOf(id), core.cancelled)
        assertEquals(1, session.transfers.jobs.value.size)
        answer.completeExceptionally(FakeCore.failure("rejected", "cancelled"))
        until("cancelled") { session.transfers.jobs.value.isEmpty() }
    }

    @Test
    fun `Text is confirmed only after it is saved`() = test {
        core.answer("claim_one_time_transfer", """{"text":"hello","senderDeviceName":"Mac"}""")
        var savedAtConfirmation = -1
        core.answer("confirm_one_time_text") {
            savedAtConfirmation = folder["data/entries"].list()!!.size
            json("null")
        }
        val session = connect()
        session.codes.claim("123 456")
        assertEquals(listOf(1, "hello", "Mac"), listOf(savedAtConfirmation, session.titles.single(), session.history.current.value.entries[0].origin))
        assertFailsWith<SessionException> { session.codes.claim("12345") }

        // A file in place of the folder makes every later write fail.
        folder["data/entries"].deleteRecursively()
        folder["data/entries"].writeText("")
        core.answer("claim_one_time_transfer", """{"text":"lost?","senderDeviceName":"Mac"}""")
        assertFailsWith<IOException> { session.codes.claim("123456") }
        assertEquals(1, core.callsTo("confirm_one_time_text").size)
    }

    @Test
    fun `Entered code approves its file`() = test {
        receiveFiles()
        core.answer("claim_one_time_transfer", """{"creatorDeviceId":"laptop","senderDeviceName":"Laptop"}""")
        val session = connect()
        session.codes.claim("123456")
        session.setAppVisible(false)
        assertEquals(setOf(BackgroundWork.OneTimeCode), session.need.value.work)
        listOffers(offer(1, "a.txt", "laptop", "one-time"), offer(2, "b.txt", "laptop", "one-time"))
        until("file by code") { session.titles == listOf("a.txt") }
        assertEquals(listOf(uuid(2)), session.transfers.offers.value.map { it.transferId })
    }

    @Test
    fun `Lost claim event is found after a reconnection`() = test {
        core.answer("create_one_time_file", """{"code":"123456","validitySeconds":60}""")
        core.answer("one_time_status", """{"code":"123456"}""")
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        assertFailsWith<SessionException> { session.codes.share(clip("second").outgoing()) }
        assertEquals("123456" to clock.now.plusSeconds(60), session.codes.share.value?.let { it.code to it.expires })

        core.answer("one_time_status", """{"code":"123456","receiverDeviceId":"laptop","receiverDeviceName":"Laptop"}""")
        core.emit("core-resync", """{"cause":"reconnected","membership":"none"}""")
        until("sent by code") { "Laptop received a.txt." in notices }
        val sent = core.callsTo("send_resumable_file").single()
        assertEquals(listOf("one-time", "123456", "laptop"), listOf("route", "oneTimeCode", "targetDeviceId").map(sent::text))
        assertNull(session.codes.share.value)
    }

    @Test
    fun `Code ends after its time`() = test {
        core.answer("create_one_time_file", """{"code":"123456","validitySeconds":60}""")
        core.fail("one_time_status", "rejected", "unavailable")
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        clock.now += Duration.ofSeconds(62)
        session.tick()
        delay(20)
        assertNotNull(session.codes.share.value)
        clock.now += Duration.ofSeconds(2)
        session.tick()
        until("expiry") { session.codes.share.value == null && workFolders().isEmpty() }
    }

    @Test
    fun `Text offer is over after the answer`() = test {
        val session = connect()
        core.emit("clipboard-incoming", """{"clipboardTransferId":"1","text":"hi","from":{"deviceName":"Mac"}}""")
        until("text offer") { session.textOffer.value == TextOffer("1", "hi", "Mac") }
        core.fail("clipboard_accept", "rejected")
        assertFailsWith<CoreFailure> { session.answerText(true) }
        assertNull(session.textOffer.value)
        core.emit("clipboard-update", """{"text":"hi","from":{"deviceName":"Mac"}}""")
        until("text") { session.history.current.value.entries.singleOrNull()?.origin == "Mac" }
    }

    @Test
    fun `Text offer waits for two minutes`() = test {
        val session = connect()
        core.emit("clipboard-incoming", """{"clipboardTransferId":"1","text":"hi","from":{"deviceName":"Mac"}}""")
        until("text offer") { session.textOffer.value != null }
        session.setAppVisible(false)
        assertEquals(setOf(BackgroundWork.Offer), session.need.value.work)
        clock.now += Duration.ofSeconds(119)
        session.tick()
        assertNotNull(session.textOffer.value)
        clock.now += Duration.ofSeconds(1)
        session.tick()
        assertNull(session.textOffer.value)
        assertFalse(session.need.value.isServiceNeeded)
    }

    @Test
    fun `Claimed code is not lost when the transfer cannot be saved`() = test {
        core.answer("create_one_time_file", """{"code":"123456","validitySeconds":60}""")
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        // A folder in the place of the temporary file lets the write fail.
        val obstacle = folder["data/transfers.enc.tmp"]
        assertTrue(obstacle.mkdir())
        core.emit("one-time-file-ready-to-send", """{"code":"123456","receiverDeviceId":"laptop","receiverDeviceName":"Laptop"}""")
        until("report") { notices.isNotEmpty() }
        assertNotNull(session.codes.share.value)
        assertTrue(obstacle.delete())
        core.answer("one_time_status", """{"code":"123456","receiverDeviceId":"laptop","receiverDeviceName":"Laptop"}""")
        core.emit("core-resync", """{"cause":"reconnected","membership":"none"}""")
        until("sent by code") { "Laptop received a.txt." in notices }
    }

    @Test
    fun `Shared content is sent and only its text and images are remembered`() = test {
        files.png = ByteBuffer.allocate(24).putLong(0x89504E470D0A1A0AuL.toLong()).putLong(0).putInt(10).putInt(10).array()
        val session = connect()
        val content = SharedContent("look", files = listOf("image/jpeg", "application/pdf").mapIndexed { i, type -> SharedFile("test:${file("$i").path}", "$i", type, null) })
        session.send(content, mac)
        until("sent") { session.transfers.jobs.value.isEmpty() }
        assertEquals(setOf("0", "1", TransferJob.BUNDLE_NAME), core.callsTo("send_resumable_file").map { it.text("name") }.toSet())
        until("history") { session.titles.size == 2 }
        assertEquals(setOf(ClipKind.Text, ClipKind.Image), session.history.current.value.entries.map { it.kind }.toSet())

        // An image that declares a huge size is sent, but it does not enter the history.
        files.png = files.png!!.copyOf().also { it[16] = 1 }
        session.history.clear()
        session.send(content.copy(text = null), mac)
        until("sent") { session.transfers.jobs.value.isEmpty() }
        delay(20)
        assertTrue(session.titles.isEmpty())
    }

    @Test
    fun `Old history expires`() = test {
        var session = open()
        session.history.add(clip("old", clock.now))
        session.history.add(clip("pinned", clock.now))
        assertTrue(session.history.pin(session.history.current.value.entries[0].id))
        clock.now += Duration.ofDays(8)
        session.tick()
        assertEquals(2, session.titles.size)
        session.changeSettings { it.copy(keepDays = 7) }
        assertEquals(listOf("pinned"), session.titles)
        session.quit()
        session = open()
        assertEquals(listOf("pinned") to 7, session.titles to session.settings.value.keepDays)
    }

    @Test
    fun `Failed history write is reported and tried again`() = test {
        val session = open()
        folder["data/entries"].writeText("")
        session.history.add(clip("a", clock.now))
        until("report") { notices.any { it.startsWith("The history could not be saved") } }
        folder["data/entries"].delete()
        session.history.add(clip("b", clock.now))
        session.quit()
        assertTrue(core.isClosed)
        assertEquals(2, open().titles.size)
    }

    @Test
    fun `Relay traffic is known while the relay has limits`() = test {
        val session = connect()
        assertNull(session.traffic.usage.value)
        core.answer("relay_usage", """{"groupBytes":1288490189,"groupLimit":5368709120,"resetsAt":1800144000000}""")
        session.traffic.refresh()
        until("usage") { session.traffic.usage.value == RelayUsage(1288490189, 5368709120, Instant.ofEpochMilli(1800144000000)) }
        core.answer("relay_usage", """{"groupBytes":5,"resetsAt":1800144000000}""")
        session.traffic.refresh()
        until("no limits") { session.traffic.usage.value == null }
        core.emit("relay-usage-warning", """{"groupBytes":4400000000,"groupLimit":5368709120,"resetsAt":1800144000000}""")
        until("warning") { session.traffic.usage.value?.usedBytes == 4400000000 }
        session.disconnect()
        assertNull(session.traffic.usage.value)
    }
}
