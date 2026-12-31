package com.sendcopy.session

import com.sendcopy.domain.BackgroundWork
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipKind
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.Contact
import com.sendcopy.domain.Delivery
import com.sendcopy.domain.DeviceGroup
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.GroupWarning
import com.sendcopy.domain.KnownDevice
import com.sendcopy.domain.Meeting
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.domain.MeetingRole
import com.sendcopy.domain.MeetingStage
import com.sendcopy.domain.Newcomer
import com.sendcopy.domain.Peer
import com.sendcopy.domain.NoticeContent
import com.sendcopy.domain.PhoneNotice
import com.sendcopy.domain.RelayUsage
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.TransferDirection
import com.sendcopy.domain.TransferJob
import com.sendcopy.domain.TransferResult
import com.sendcopy.session.FakeCore.Companion.device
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
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import kotlinx.serialization.json.JsonElement

/** Behaviour of the session with a core whose answers and failures the test decides. */
class SessionTest {
    private val server = "https://relay.example"
    private val mac = Peer("mac", "Mac", "macos", true)
    private val macDevice = device("mac", "Mac", "macos")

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

    /** The phone is in a group with a Mac. */
    private suspend fun CoroutineScope.connectGroup(): RelaySession {
        core.setDevices(listOf(macDevice))
        return connect()
    }

    private suspend fun RelaySession.quit() {
        close()
        sessions -= this
    }

    private fun file(name: String, text: String = "abc") = folder[name].apply { writeText(text) }
    private fun offer(id: Int, name: String = "a.txt", sender: String = "mac", content: String = "file", needsApproval: Boolean = true) =
        """{"transferId":"${uuid(id)}","fileName":"$name","fileSize":3,"senderDeviceId":"$sender","senderDeviceName":"Mac","content":"$content","needsApproval":$needsApproval}"""
    private fun uuid(id: Int) = "00000000-0000-0000-0000-00000000000$id"

    /** Lets a receive command save the file, as the core does. */
    private fun receiveFiles(confirmation: String = "confirmed") = core.answer("receive_file") {
        File(it.text("destination")!!).writeText("abc")
        json("""{"confirmation":"$confirmation"}""")
    }

    private fun listOffers(vararg offers: String) {
        core.answer("pending_offers", offers.joinToString(",", "[", "]"))
        core.emit("offers-changed")
    }

    private suspend fun RelaySession.receive(offer: String, all: Boolean = false) {
        listOffers(offer)
        until("offer") { transfers.offers.value.size == 1 }
        transfers.accept(transfers.offers.value[0], all)
    }

    private fun meeting(stage: String, more: String = "", purpose: String = "join", role: String = "guest") =
        core.emit("meeting", """{"stage":"$stage","purpose":"$purpose","role":"$role"$more}""")

    /** The host of a transfer hears which code was used. */
    private fun used(code: String?) = code?.let { ""","code":"$it"""" }.orEmpty()

    private fun endMeeting(purpose: String, role: String, code: String? = null) =
        meeting("done", ""","deviceId":"laptop","deviceName":"Laptop","platform":"linux"${used(code)}""", purpose, role)

    private fun failMeeting(purpose: String, reason: String, role: String = "guest", code: String? = null) =
        meeting("failed", ""","reason":"$reason","message":"why"${used(code)}""", purpose, role)

    private fun answerCode(code: String = "123456") = core.answer("create_one_time_code", """{"qr":"SENDCOPY1:abc","code":"$code","expiresAt":1,"validitySeconds":60}""")

    private fun workFolders() = folder["data/staging"].list().orEmpty().toList()
    private val RelaySession.titles get() = history.current.value.entries.map { it.title }

    @Test
    fun `Core keeps its state in a folder of its own and gets the same seed`() = test {
        val first = connect()
        val settings = core.connected.single()
        assertEquals(listOf<Any>(server, folder["data/core"], "Phone", false), listOf(settings.server, settings.stateDirectory, settings.deviceName, settings.reset))
        val seed = secrets.values.getValue("device-seed")
        first.quit()
        core = FakeCore()
        val session = open()
        until("automatic connection") { session.state.value == ConnectionState.Online }
        assertTrue(seed.contentEquals(secrets.values["device-seed"]))
        assertEquals(setOf("device-seed", "vault-key"), secrets.values.keys.toSet())
    }

    @Test
    fun `Everything about devices comes from one command`() = test {
        val laptop = device("laptop", "Laptop", "linux", more = ""","rule":"allow","tag":"Work"""")
        core.setDevices(listOf(macDevice, device("pc", "PC", "windows", false)), listOf(laptop), listOf(device("new", "New", "ios")))
        val session = connect()
        val group = DeviceGroup(FakeCore.WORDS, listOf(mac, Peer("pc", "PC", "windows", false)))
        assertEquals(group, session.devices.list.value.group)
        assertEquals(listOf(KnownDevice("laptop", "Laptop", "linux", true, DeviceRule.Allow, "Work")), session.devices.list.value.saved)
        assertEquals(listOf(Contact("new", "New", "ios")), session.devices.list.value.contacts)
        // This command answers without the relay, so it never waits behind one that needs it.
        assertEquals(CoreLane.Local, core.lanes["devices"])

        // Without the relay the core still knows them, but it reaches nobody.
        core.setDevices(listOf(device("mac", "Mac", "macos", false)))
        core.emit("core-offline")
        until("offline") { session.state.value == ConnectionState.Reconnecting && session.devices.list.value.group?.members == listOf(mac.copy(isOnline = false)) }
        core.setDevices(listOf("""{"deviceId":"mac","deviceName":null,"platform":null,"isConnected":false}"""), isStopped = true, warning = """{"deviceName":"PC"}""")
        core.emit("core-resync", """{"cause":"reconnected"}""")
        until("devices") { session.devices.list.value.group?.isStopped == true }
        val stopped = session.devices.list.value.group!!
        assertEquals(listOf(true, GroupWarning("PC"), Peer("mac", "Device", "", false)), listOf(stopped.isStopped, stopped.warning, stopped.members.single()))
    }

    @Test
    fun `Group is created, left and forgotten`() = test {
        val session = connect()
        core.answer("create_group") { core.setDevices(emptyList()); json("null") }
        session.devices.createGroup()
        assertEquals(FakeCore.WORDS, session.devices.list.value.group?.pairingCode)
        core.fail("leave_group", "timeout")
        assertFailsWith<CoreFailure> { session.devices.leaveGroup() }
        assertNotNull(session.devices.list.value.group)
        core.answer("forget_group") { core.setDevices(); json("null") }
        session.devices.forgetGroup()
        assertNull(session.devices.list.value.group)
    }

    @Test
    fun `New member is shown until the user has seen it`() = test {
        val session = connectGroup()
        // The event can come before the list has the member.
        core.emit("member-added", """{"deviceId":"pc","deviceName":"PC","addedBy":null}""")
        core.emit("member-added", """{"deviceId":"tab","deviceName":"Tablet","addedBy":"Mac"}""")
        delay(20)
        assertTrue(session.devices.newcomers.value.isEmpty())
        core.changeDevices(listOf(macDevice, device("pc", "PC", "windows"), device("tab", "Tablet", "android")))
        until("both") { session.devices.newcomers.value == listOf(Newcomer("pc", "PC", null), Newcomer("tab", "Tablet", "Mac")) }
        core.answer("undo_join") { core.setDevices(listOf(macDevice, device("tab", "Tablet", "android"))); json("null") }
        session.devices.undoJoin(session.devices.newcomers.value[0])
        assertEquals("pc", core.callsTo("undo_join").single().text("deviceId"))
        assertEquals(listOf("tab"), session.devices.newcomers.value.map { it.id })
        // Somebody else removed it.
        core.changeDevices(listOf(macDevice))
        until("gone") { session.devices.newcomers.value.isEmpty() }
    }

    @Test
    fun `Removal from the group is told`() = test {
        val session = connectGroup()
        core.setDevices()
        core.emit("removed-from-group", """{"by":"Mac"}""")
        until("notice") { "Mac removed this phone from the group." in notices && session.devices.list.value.group == null }
        core.emit("removed-from-group", """{"by":null}""")
        until("no name") { "This phone is no longer in the group." in notices }
    }

    @Test
    fun `Damaged state asks before the phone starts again`() = test {
        core.problem = FakeCore.failure("rejected", "state_damaged")
        val session = open()
        assertFailsWith<CoreFailure> { session.connect(server) }
        assertTrue(session.isDamaged.value)
        clock.now += Duration.ofMinutes(5)
        session.tick()
        delay(20)
        assertEquals(1 to false, core.connections to core.connected[0].reset)
        core.problem = null
        session.startAgain()
        assertEquals(listOf<Any>(ConnectionState.Online, false, true), listOf(session.state.value, session.isDamaged.value, core.connected[1].reset))
    }

    @Test
    fun `No new start without the yes of the user`() = test {
        core.problem = FakeCore.failure("rejected", "state_damaged")
        val session = open()
        runCatching { session.connect(server) }
        session.disconnect()
        assertEquals(listOf(false, false), listOf(session.isDamaged.value, session.settings.value.autoConnect))
        clock.now += Duration.ofMinutes(5)
        session.tick()
        delay(20)
        assertEquals(1, core.connections)
    }

    @Test
    fun `Guest sees its number and says whether it was accepted`() = test {
        val session = connect()
        core.answer("meeting", """{"stage":"waiting","purpose":"join","role":"guest"}""")
        session.meetings.enter("one-two-three-four")
        assertEquals("one-two-three-four", core.callsTo("enter_code").single().text("code"))
        assertEquals(Meeting(MeetingStage.Waiting, MeetingPurpose.Join, MeetingRole.Guest), session.meetings.current.value)
        // The member can take a while, also when the user looks at another app.
        session.setAppVisible(false)
        assertEquals(setOf(BackgroundWork.Joining), session.need.value.work)
        meeting("show-number", ""","number":"123456"""")
        until("number") { session.meetings.current.value?.number == "123456" }
        meeting("confirm")
        until("question") { session.meetings.current.value?.stage == MeetingStage.Confirm }
        core.answer("meeting", """{"stage":"finishing","purpose":"join","role":"guest"}""")
        session.meetings.confirmNumber()
        assertEquals(1, core.callsTo("confirm_number").size)
        core.answer("meeting")
        core.setDevices(listOf(device("laptop", "Laptop", "linux")))
        endMeeting("join", "guest")
        until("end") { session.meetings.current.value == null && "This phone is now in a group with Laptop." in notices }
        session.tick()
        assertFalse(session.need.value.isServiceNeeded)
    }

    @Test
    fun `Member opens a request and types the number`() = test {
        val session = connectGroup()
        core.answer("join_requests", """[{"meetingId":"m1","expiresAt":1},{"meetingId":"m2","expiresAt":1}]""")
        core.emit("requests-changed")
        until("requests") { session.meetings.requests.value == listOf("m1", "m2") }
        core.answer("join_requests", """[{"meetingId":"m1","expiresAt":1}]""")
        session.meetings.decline("m2")
        assertEquals("m2", core.callsTo("decline_request").single().text("meetingId"))
        core.answer("join_requests", "[]")
        core.answer("meeting", """{"stage":"enter-number","purpose":"join","role":"host","deviceName":"PC"}""")
        session.meetings.open("m1")
        assertEquals(emptyList<String>() to "PC", session.meetings.requests.value to session.meetings.current.value?.deviceName)
        core.answer("meeting", """{"stage":"finishing","purpose":"join","role":"host"}""")
        session.meetings.enterNumber("123456")
        assertEquals("123456", core.callsTo("enter_number").single().text("number"))
        assertEquals(true, session.meetings.current.value?.isNumberAccepted)
    }

    @Test
    fun `Failed meeting tells why unless the user cancelled it`() = test {
        val session = connect()
        meeting("waiting")
        until("meeting") { session.meetings.current.value != null }
        session.meetings.cancel()
        assertEquals(CoreLane.Local, core.lanes["cancel_meeting"])
        failMeeting("join", "cancelled")
        delay(20)
        assertTrue(notices.isEmpty() && session.meetings.current.value == null)
        meeting("waiting")
        failMeeting("join", "timeout")
        until("notice") { notices == listOf("why") }
    }

    @Test
    fun `Lost event does not leave a meeting behind`() = test {
        val session = connect()
        meeting("waiting")
        until("meeting") { session.meetings.current.value != null }
        clock.now += Duration.ofSeconds(3)
        session.tick()
        until("end") { session.meetings.current.value == null }
    }

    @Test
    fun `Code of the group is renewed while the user looks at it`() = test {
        var number = 0
        core.answer("show_group_code") { json("""{"qr":"SENDCOPY1:${++number}","code":"one-two-three-four","validitySeconds":120}""") }
        val session = connectGroup()
        session.meetings.showGroupCode()
        assertEquals("SENDCOPY1:1" to clock.now.plusSeconds(120), session.meetings.groupCode.value?.let { it.qr to it.expires })
        clock.now += Duration.ofSeconds(120)
        session.tick()
        until("new code") { session.meetings.groupCode.value?.qr == "SENDCOPY1:2" }
        // The code works for one device, also when that one does not get far.
        meeting("finishing", role = "host")
        failMeeting("join", "timeout", role = "host")
        until("failure") { notices.isNotEmpty() }
        session.tick()
        until("another code") { session.meetings.groupCode.value?.qr == "SENDCOPY1:3" }
        endMeeting("join", "host")
        until("closed") { session.meetings.groupCode.value == null && core.callsTo("hide_code").size == 1 }
        clock.now += Duration.ofMinutes(5)
        session.tick()
        delay(20)
        assertEquals(3, number)
        assertEquals(CoreLane.Local, core.lanes["hide_code"])
    }

    @Test
    fun `Code of the group follows the group`() = test {
        fun answer(words: String) = core.answer("show_group_code", """{"qr":"SENDCOPY1:$words","code":"$words","validitySeconds":120}""")
        answer(FakeCore.WORDS)
        val session = connectGroup()
        session.meetings.showGroupCode()
        // The words change when a device was removed.
        answer("five-six-seven-eight")
        core.answer("devices", """{"group":{"pairingCode":"five-six-seven-eight","isStopped":false,"warning":null,"members":[$macDevice]},"saved":[],"contacts":[]}""")
        core.emit("devices-changed")
        until("new words") { session.tick(); session.meetings.groupCode.value?.code == "five-six-seven-eight" }
        assertEquals(2, core.callsTo("show_group_code").size)
        core.setDevices(listOf(macDevice), isStopped = true)
        core.emit("devices-changed")
        until("closed") { session.meetings.groupCode.value == null && core.callsTo("hide_code").isNotEmpty() }
    }

    @Test
    fun `Only one code is shown at a time`() = test {
        answerCode()
        core.answer("show_group_code", """{"qr":"SENDCOPY1:1","code":"${FakeCore.WORDS}","validitySeconds":120}""")
        val session = connectGroup()
        session.meetings.showGroupCode()
        assertFailsWith<SessionException> { session.codes.share(clip("hello").outgoing()) }
        session.meetings.hideGroupCode()
        session.codes.share(clip("hello").outgoing())
        assertFailsWith<SessionException> { session.meetings.showGroupCode() }
        assertNull(session.meetings.groupCode.value)
        session.codes.cancel()
        session.meetings.showGroupCode()
        assertNotNull(session.meetings.groupCode.value)
    }

    @Test
    fun `Code of the group that comes too late is not shown`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("show_group_code") { answer.await() }
        val session = connectGroup()
        val showing = launch { session.meetings.showGroupCode() }
        until("request") { core.callsTo("show_group_code").isNotEmpty() }
        session.meetings.hideGroupCode()
        answer.complete(json("""{"qr":"SENDCOPY1:1","code":"one-two-three-four","validitySeconds":120}"""))
        showing.join()
        assertNull(session.meetings.groupCode.value)
        until("hidden") { core.callsTo("hide_code").size == 2 }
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
        listOffers(offer(1, needsApproval = false), offer(2, "b.txt"))
        until("group file") { "a.txt" in session.titles }
        assertEquals(listOf("b.txt"), session.transfers.offers.value.map { it.fileName })
    }

    @Test
    fun `Known device is saved, changed and used`() = test {
        core.setDevices(contacts = listOf(device("pc", "PC", "windows")))
        val session = connect()
        core.setDevices(saved = listOf(device("pc", "PC", "windows", more = ""","rule":"ask","tag":"Work"""")))
        session.devices.save(session.devices.list.value.contacts.single())
        assertEquals(listOf("pc", "ask"), core.callsTo("save_device").single().let { listOf(it.text("deviceId"), it.text("rule")) })
        val pc = session.devices.list.value.saved.single()
        assertEquals(KnownDevice("pc", "PC", "windows", true, DeviceRule.Ask, "Work"), pc)
        assertTrue(session.devices.list.value.contacts.isEmpty())

        session.devices.setRule(pc, DeviceRule.Deny)
        session.devices.setTag(pc, " Family ")
        assertEquals(listOf("deny" to null, null to "Family"), core.callsTo("update_device").map { it.text("rule") to it.text("tag") })
        session.transfers.send(listOf(outgoing(file("a.txt"))), pc.peer)
        until("sent") { core.callsTo("send_file").isNotEmpty() }
        assertEquals("pc", core.callsTo("send_file").single().text("deviceId"))
        session.devices.forget(pc)
        assertEquals("pc", core.callsTo("forget_device").single().text("deviceId"))
    }

    private fun answerTexts(vararg states: String) =
        core.answer("send_text_to_group", states.joinToString(",", "[", "]") { """{"deviceId":"mac","state":"$it","messageId":"1"}""" })

    @Test
    fun `Copied text reaches the group only when the user wants that`() = test {
        answerTexts("received")
        val session = connectGroup()
        session.remember(SharedContent("off"))
        session.changeSettings { it.copy(sharesCopies = true) }
        session.remember(SharedContent("secret", isSensitive = true))
        session.remember(SharedContent("hello"))
        session.remember(SharedContent("hello"))
        core.emit("text", """{"messageId":"1","deviceId":"mac","deviceName":"Mac","text":"from Mac"}""")
        until("received") { "from Mac" in session.titles }
        // The text of the group does not go back to it.
        session.remember(SharedContent("from Mac"))
        until("notice") { "Copied text sent to your group." in notices }
        delay(20)
        assertEquals(listOf("hello"), core.callsTo("send_text_to_group").map { it.text("text") })
        // It waits up to 15 seconds for the receipts, so other commands must not wait behind it.
        assertEquals(CoreLane.Own, core.lanes["send_text_to_group"])
    }

    @Test
    fun `Copied text waits a moment for the connection`() = test {
        answerTexts("received")
        val session = open()
        session.changeSettings { it.copy(sharesCopies = true) }
        session.remember(SharedContent("hello"))
        // The core still reads who is in the group.
        core.setDevices(listOf(macDevice), isStopped = true)
        session.connect(server)
        delay(20)
        assertTrue(core.callsTo("send_text_to_group").isEmpty())
        core.changeDevices(listOf(macDevice))
        until("sent") { core.callsTo("send_text_to_group").size == 1 }
        core.changeDevices(listOf(device("mac", "Mac", "macos", false)))
        until("alone") { session.devices.list.value.group!!.members.none { it.isOnline } }
        session.remember(SharedContent("too old"))
        clock.now += Duration.ofMinutes(1)
        core.changeDevices(listOf(macDevice))
        until("back") { session.devices.list.value.group!!.members.any { it.isOnline } }
        delay(20)
        assertEquals(1, core.callsTo("send_text_to_group").size)

        // It never arrived, so the user can copy it again. The same holds after a failure.
        core.fail("send_text_to_group", "timeout")
        session.remember(SharedContent("too old"))
        until("failure") { "why" in notices }
        answerTexts("offline")
        session.remember(SharedContent("too old"))
        until("nobody") { core.callsTo("send_text_to_group").size == 3 }
        delay(20)
        answerTexts("received")
        session.remember(SharedContent("too old"))
        until("sent again") { core.callsTo("send_text_to_group").size == 4 }
    }

    @Test
    fun `Only a reachable device without a receipt is named`() = test {
        core.answer("send_text_to_group", """[{"deviceId":"mac","state":"unconfirmed"},{"deviceId":"pc","state":"offline"},{"deviceId":"tab","state":"received"}]""")
        core.setDevices(listOf(macDevice, device("pc", "PC", "windows", false), device("tab", "Tablet", "android")))
        val session = connect()
        session.changeSettings { it.copy(sharesCopies = true) }
        session.remember(SharedContent("hello"))
        until("notice") { notices == listOf("Mac may not have received the text.") }
    }

    @Test
    fun `Received text is copied unless the user turned that off`() = test {
        val session = connect()
        val copied = mutableListOf<String>()
        collectors += launch(start = CoroutineStart.UNDISPATCHED) { session.toCopy.collect { copied += it.title } }
        core.emit("text", """{"messageId":"1","deviceName":"Mac","text":"one"}""")
        until("copied") { copied == listOf("one") }
        session.changeSettings { it.copy(copiesReceived = false) }
        core.emit("text", """{"messageId":"2","deviceName":"Mac","text":"two"}""")
        until("received") { "two" in session.titles }
        delay(20)
        assertEquals(listOf("one"), copied)
    }

    @Test
    fun `New name reaches the relay and survives a restart`() = test {
        val session = connect()
        session.rename(" Pocket ")
        assertEquals("Pocket", core.callsTo("rename").single().text("deviceName"))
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
        assertTrue(core.callsTo("rename").isEmpty())
        core.emit("core-resync", """{"cause":"reconnected"}""")
        until("name") { core.callsTo("rename").singleOrNull()?.text("deviceName") == "Pocket" }
        core.emit("core-resync", """{"cause":"reconnected"}""")
        delay(20)
        assertEquals(1, core.callsTo("rename").size)
    }

    @Test
    fun `Failed connection is tried again and reported once`() = test {
        core.setDevices(listOf(macDevice))
        core.problem = FakeCore.failure("timeout")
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
        core.problem = null
        clock.now += Duration.ofSeconds(10)
        session.tick()
        until("connected with group") { session.state.value == ConnectionState.Online && session.devices.list.value.group != null }
    }

    @Test
    fun `Disconnecting ends an attempt to connect`() = test {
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
        assertEquals(before + 1 to 0, core.callsTo("disconnect").size to core.callsTo("devices").size)
        assertEquals(ConnectionState.Disconnected to false, session.state.value to session.settings.value.autoConnect)
    }

    @Test
    fun `Everything is read again after lost events`() = test {
        val session = connectGroup()
        val ops = listOf("devices", "meeting", "join_requests", "pending_offers", "relay_usage")
        until("first look") { ops.all { core.callsTo(it).isNotEmpty() } }
        core.calls.clear()
        core.setDevices(listOf(macDevice, device("pc", "PC", "windows")))
        core.emit("core-resync", """{"cause":"overflow"}""")
        until("second look") { ops.all { core.callsTo(it).size == 1 } }
        assertEquals(2, session.devices.list.value.group?.members?.size)
    }

    @Test
    fun `Transfer of another relay does not hold the service`() = test {
        core.fail("send_file", "disconnected")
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
        val session = connectGroup()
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
        until("return") { session.state.value == ConnectionState.Online && session.devices.list.value.group != null }
        assertTrue(session.settings.value.autoConnect)
    }

    @Test
    fun `Stay reachable connects also from the background`() = test {
        val first = connectGroup()
        first.changeSettings { it.copy(staysReachable = true) }
        first.quit()

        core = FakeCore()
        core.setDevices(listOf(macDevice))
        val session = open(isVisible = false)
        session.tick()
        assertEquals(setOf(BackgroundWork.StayReachable), session.need.value.work)
        until("connection") { session.state.value == ConnectionState.Online }
        clock.now += Duration.ofHours(1)
        session.tick()
        delay(20)
        assertEquals(ConnectionState.Online, session.state.value)
        core.setDevices()
        session.devices.leaveGroup()
        session.tick()
        assertFalse(session.need.value.isServiceNeeded)
    }

    @Test
    fun `Known device is enough to stay reachable`() = test {
        fun list(rule: String) = core.setDevices(saved = listOf(device("pc", "PC", "windows", false, ""","rule":"$rule","tag":""""")))
        list("ask")
        val first = connect()
        assertTrue(first.settings.value.hasSenders)
        first.changeSettings { it.copy(staysReachable = true) }
        first.quit()

        core = FakeCore()
        list("deny")
        val session = open(isVisible = false)
        session.tick()
        assertEquals(setOf(BackgroundWork.StayReachable), session.need.value.work)
        until("connection") { session.state.value == ConnectionState.Online }
        // Now nobody can send without a new code.
        until("new list") { !session.settings.value.hasSenders }
        session.tick()
        assertFalse(session.need.value.isConnectionNeeded)
    }

    @Test
    fun `Running transfer keeps the connection`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_file") { answer.await() }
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
        core.answer("create_group") { answer.await() }
        val session = connect()
        val screen = launch { session.devices.createGroup() }
        until("request") { core.callsTo("create_group").isNotEmpty() }
        core.setDevices(emptyList())
        screen.cancel()
        answer.complete(json("null"))
        until("group") { session.devices.list.value.group != null }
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
        core.answer("send_file") { if (it.text("name") == "a.txt") throw FakeCore.failure("rejected", "declined") else json("null") }
        session.transfers.send(listOf(outgoing(file("a.txt")), outgoing(file("b.txt"))), mac)
        until("second file") { "Mac received b.txt." in notices }
        val stopped = session.transfers.jobs.value.single()
        assertEquals("a.txt" to "why", stopped.name to stopped.problem)
        assertNotEquals(core.callsTo("send_file").first().text("transferId"), stopped.id)

        core.answer("send_file")
        session.transfers.retry()
        until("retry") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        assertEquals(stopped.id, core.callsTo("send_file").last().text("transferId"))
    }

    @Test
    fun `Finished transfers stay in a list of their own`() = test {
        core.answer("send_file") { if (it.text("name") == "b.txt") throw FakeCore.failure("integrity") else json("null") }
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
        core.answer("send_file") { answer.await() }
        val session = connect()
        val original = file("a.txt")
        session.transfers.send(listOf(outgoing(original)), mac)
        // The other app takes its file back.
        original.delete()
        until("start") { core.callsTo("send_file").isNotEmpty() }
        assertEquals("abc", File(core.callsTo("send_file").single().text("path")!!).readText())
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
        assertTrue(core.callsTo("send_file").isEmpty())
    }

    @Test
    fun `Unsaved transfer never reaches the relay`() = test {
        val session = connect()
        // A folder in place of the temporary file makes the list impossible to save.
        folder["data/open-transfers.enc.tmp"].mkdirs()
        assertFailsWith<IOException> { session.transfers.send(listOf(outgoing(file("a.txt"))), mac) }
        assertTrue(session.transfers.jobs.value.isEmpty() && workFolders().isEmpty())
        session.tick()
        delay(20)
        assertTrue(core.callsTo("send_file").isEmpty())
    }

    @Test
    fun `Recent transfer continues by itself after a restart, an old one asks`() = test {
        core.fail("send_file", "disconnected")
        var session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("interruption") { session.transfers.running.value.isEmpty() }
        val id = session.transfers.jobs.value.single().id
        session.quit()

        core = FakeCore().apply { fail("send_file", "disconnected") }
        session = open()
        until("same ID") { core.callsTo("send_file").map { it.text("transferId") } == listOf(id) }
        until("interruption") { session.transfers.running.value.isEmpty() }
        session.quit()

        clock.now += Duration.ofHours(1)
        core = FakeCore()
        session = open()
        until("connection") { session.state.value == ConnectionState.Online }
        delay(20)
        assertNotNull(session.transfers.jobs.value.single().problem)
        assertTrue(core.callsTo("send_file").isEmpty())
        session.transfers.retry(setOf(id))
        until("retry") { session.transfers.jobs.value.isEmpty() }
        assertEquals(id, core.callsTo("send_file").single().text("transferId"))
    }

    @Test
    fun `Outage pauses new attempts for a moment`() = test {
        core.fail("send_file", "transport")
        val session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("failure") { core.callsTo("send_file").isNotEmpty() && session.transfers.running.value.isEmpty() }
        core.answer("send_file")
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
        listOffers(offer(1), """{"transferId":"${uuid(2)}"}""", offer(3))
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
        // The core has the offer itself. The copy in Downloads needs as much space again.
        val request = core.callsTo("receive_file").single()
        assertEquals(uuid(1) to json("3"), request.text("transferId") to request["spareBytes"])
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
        assertEquals(1, core.callsTo("receive_file").size)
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
        listOffers(offer(2, "b.txt"), offer(3, content = "clipboard"), offer(4, "c.txt", "laptop"))
        until("second file") { session.titles.size == 2 }
        assertEquals(listOf(uuid(3), uuid(4)), session.transfers.offers.value.map { it.transferId })
    }

    @Test
    fun `Receive all ends when its first file is cancelled at once`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("receive_file") { answer.await() }
        val session = connect()
        listOffers(offer(1))
        until("offer") { session.transfers.offers.value.size == 1 }
        // The transfer is in the list before it is saved, and the user can cancel it then.
        val cancelling = launch(start = CoroutineStart.UNDISPATCHED) { session.transfers.discard(session.transfers.jobs.first { it.isNotEmpty() }.map { it.id }.toSet()) }
        session.transfers.accept(session.transfers.offers.value[0], all = true)
        cancelling.join()
        assertTrue(core.callsTo("receive_file").isEmpty() && session.transfers.jobs.value.isEmpty())
        clock.now += Duration.ofMinutes(2)
        listOffers(offer(2, "b.txt"))
        until("question for the next file") { session.transfers.offers.value.map { it.transferId } == listOf(uuid(2)) }
    }

    @Test
    fun `Receive all ends when its file cannot be accepted`() = test {
        receiveFiles()
        val session = connect()
        session.receive(offer(1), all = true)
        until("first file") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        val blocked = folder["data/open-transfers.enc.tmp"].apply { mkdirs() }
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
        core.fail("receive_file", "io")
        val session = connect()
        session.receive(offer(1))
        until("failure") { session.transfers.jobs.value.singleOrNull()?.problem != null }
        session.transfers.cancel(uuid(1))
        until("relay informed") { core.callsTo("discard_transfer").map { it.text("transferId") } == listOf(uuid(1)) }
        until("cleaned up") { session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
    }

    @Test
    fun `Relay hears later of a transfer that ended without a connection`() = test {
        core.fail("receive_file", "io")
        var session = connect()
        session.receive(offer(1))
        until("failure") { session.transfers.jobs.value.singleOrNull()?.problem != null }
        core.fail("discard_transfer", "disconnected")
        session.transfers.discard(setOf(uuid(1)))
        until("attempt") { core.callsTo("discard_transfer").size == 1 }
        // The relay still offers it, but the user has already said no.
        core.emit("offers-changed")
        delay(20)
        assertTrue(session.transfers.offers.value.isEmpty() && session.transfers.jobs.value.isEmpty())
        session.quit()

        core = FakeCore().apply { fail("discard_transfer", "rejected", "unavailable") }
        session = open()
        until("relay informed") { core.callsTo("discard_transfer").map { it.text("transferId") } == listOf(uuid(1)) }
        delay(20)
        core.emit("core-resync", """{"cause":"reconnected"}""")
        delay(20)
        assertEquals(1, core.callsTo("discard_transfer").size, "Every answer of the relay ends it.")
    }

    @Test
    fun `Transfer that the core has not started is cancelled too`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_file") { answer.await() }
        val session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("start") { core.callsTo("send_file").isNotEmpty() }
        core.canCancel = false
        session.transfers.cancel(session.transfers.jobs.value.single().id)
        session.tick()
        assertTrue(core.cancelled.isEmpty())
        core.canCancel = true
        session.tick()
        session.tick()
        assertEquals(1, core.cancelled.size)
        answer.completeExceptionally(FakeCore.failure("rejected", "cancelled"))
        until("end") { session.transfers.jobs.value.isEmpty() }
    }

    @Test
    fun `Cancelled transfer does not continue after a lost connection`() = test {
        for (code in listOf("disconnected", "io")) {
            val answer = CompletableDeferred<JsonElement>()
            core.answer("send_file") { answer.await() }
            val session = sessions.firstOrNull() ?: connect()
            core.calls.clear()
            session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
            until("start") { core.callsTo("send_file").isNotEmpty() }
            // The core has just stopped, and the app does not know it yet.
            core.canCancel = false
            session.transfers.cancel(session.transfers.jobs.value.single().id)
            answer.completeExceptionally(FakeCore.failure(code))
            until("end after $code") { session.transfers.jobs.value.isEmpty() && core.callsTo("discard_transfer").size == 1 }
            assertEquals(TransferResult.Cancelled, session.transfers.recent.value.first().result)
            clock.now += Duration.ofSeconds(5)
            session.tick()
            delay(20)
            assertEquals(1, core.callsTo("send_file").size)
        }
    }

    @Test
    fun `Discarded transfer does not come back after a crash`() = test {
        core.fail("send_file", "disconnected")
        var session = connect()
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("interruption") { session.transfers.running.value.isEmpty() && session.transfers.jobs.value.size == 1 }
        val id = session.transfers.jobs.value.single().id
        // The list of transfers was not saved any more.
        val list = folder["data/open-transfers.enc"].readBytes()
        core.fail("discard_transfer", "disconnected")
        session.transfers.discard(setOf(id))
        until("attempt") { core.callsTo("discard_transfer").isNotEmpty() }
        session.quit()
        folder["data/open-transfers.enc"].writeBytes(list)

        core = FakeCore()
        session = open()
        until("relay informed") { core.callsTo("discard_transfer").map { it.text("transferId") } == listOf(id) }
        until("cleaned up") { workFolders().isEmpty() }
        assertTrue(session.transfers.jobs.value.isEmpty() && core.callsTo("send_file").isEmpty())
        session.quit()
        // Now the list is saved without it.
        core = FakeCore()
        session = open()
        until("connection") { session.state.value == ConnectionState.Online }
        delay(20)
        assertTrue(session.transfers.jobs.value.isEmpty() && core.callsTo("send_file").isEmpty())
    }

    @Test
    fun `Accepted file waits for its offer after a restart`() = test {
        core.fail("receive_file", "disconnected")
        var session = connect()
        session.receive(offer(1))
        until("interruption") { core.callsTo("receive_file").isNotEmpty() && session.transfers.running.value.isEmpty() }
        session.quit()

        core = FakeCore()
        val offers = CompletableDeferred<JsonElement>()
        core.answer("pending_offers") { offers.await() }
        core.fail("receive_file", "rejected", "unavailable")
        session = open()
        until("question") { core.callsTo("pending_offers").isNotEmpty() }
        delay(20)
        assertTrue(core.callsTo("receive_file").isEmpty(), "The core does not know the offer yet.")
        offers.complete(json("[]"))
        until("first attempt") { core.callsTo("receive_file").size == 1 && session.transfers.running.value.isEmpty() }
        assertNull(session.transfers.jobs.value.single().problem)
        // The sender had to send its offer again.
        receiveFiles()
        clock.now += Duration.ofSeconds(5)
        session.tick()
        until("file") { session.titles == listOf("a.txt") }
    }

    @Test
    fun `Offers are read again after a failure`() = test {
        core.fail("pending_offers", "timeout")
        val session = connect()
        until("failure") { core.callsTo("pending_offers").size == 1 }
        delay(20)
        core.answer("pending_offers", "[${offer(1)}]")
        clock.now += Duration.ofSeconds(5)
        session.tick()
        until("offer") { session.transfers.offers.value.size == 1 }
    }

    @Test
    fun `Transfer that is cancelled at once never starts`() = test {
        val session = connect()
        core.canCancel = false
        // The first moment in which the user sees it as running.
        val cancelling = launch(start = CoroutineStart.UNDISPATCHED) { session.transfers.cancel(session.transfers.running.first { it.isNotEmpty() }.single()) }
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        cancelling.join()
        until("end") { session.transfers.recent.value.singleOrNull()?.result == TransferResult.Cancelled }
        until("relay informed") { core.callsTo("discard_transfer").size == 1 }
        assertTrue(core.callsTo("send_file").isEmpty() && session.transfers.jobs.value.isEmpty())
    }

    /** Clipboard content that the core has downloaded, but that did not reach the history. */
    private suspend fun RelaySession.downloadClipboard() {
        receiveFiles()
        core.fail("unpack_clipboard_bundle", "io")
        listOffers(offer(1, content = "clipboard", needsApproval = false))
        until("failure") { transfers.jobs.value.singleOrNull()?.problem != null }
        val text = folder["part"].apply { writeText("only copy") }
        core.answer("unpack_clipboard_bundle", """[{"format":"text","path":"${text.path}"}]""")
    }

    @Test
    fun `Downloaded clipboard is stored also when its transfer fails later`() = test {
        val session = connect()
        for (reason in listOf("unavailable", "cancelled")) {
            session.downloadClipboard()
            core.fail("receive_file", "rejected", reason)
            session.transfers.retry()
            until("stored after $reason") { session.titles == listOf("only copy") && session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
            assertEquals(TransferResult.Done, session.transfers.recent.value.first().result)
            session.history.clear()
            session.transfers.clearRecent()
        }
    }

    @Test
    fun `Downloaded clipboard is stored before it is discarded`() = test {
        val session = connect()
        session.downloadClipboard()
        session.transfers.discard(setOf(uuid(1)))
        until("stored") { session.titles == listOf("only copy") && workFolders().isEmpty() }
    }

    @Test
    fun `Discarded clipboard stays in the list until it is stored`() = test {
        val session = connect()
        session.downloadClipboard()
        val list = folder["data/open-transfers.enc"]
        val before = list.readBytes()
        val unpacking = CompletableDeferred<JsonElement>()
        core.answer("unpack_clipboard_bundle") { unpacking.await() }
        session.transfers.discard(setOf(uuid(1)))
        until("start") { core.callsTo("unpack_clipboard_bundle").size == 2 }
        session.tick()
        delay(20)
        // The app can end now, and the next start needs the job to find the file.
        assertTrue(before.contentEquals(list.readBytes()) && core.callsTo("discard_transfer").isEmpty() && workFolders().isNotEmpty())
        unpacking.complete(json("""[{"format":"text","path":"${folder["part"].path}"}]"""))
        until("stored") { session.titles == listOf("only copy") && session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        until("relay informed") { core.callsTo("discard_transfer").size == 1 }
    }

    @Test
    fun `Discarded clipboard is stored after a crash`() = test {
        var session = connect()
        session.downloadClipboard()
        val list = folder["data/open-transfers.enc"].readBytes()
        val content = File(session.transfers.jobs.value.single().path)
        core.fail("discard_transfer", "disconnected")
        session.transfers.discard(setOf(uuid(1)))
        until("attempt") { core.callsTo("discard_transfer").isNotEmpty() && workFolders().isEmpty() }
        session.history.clear()
        session.quit()
        // The app had ended before it stored the content.
        folder["data/open-transfers.enc"].writeBytes(list)
        content.parentFile!!.mkdirs()
        content.writeText("abc")
        folder["part"].writeText("only copy")

        core = FakeCore()
        core.answer("unpack_clipboard_bundle", """[{"format":"text","path":"${folder["part"].path}"}]""")
        session = open()
        until("stored") { session.titles == listOf("only copy") && session.transfers.jobs.value.isEmpty() && workFolders().isEmpty() }
        assertTrue(core.callsTo("receive_file").isEmpty())
    }

    @Test
    fun `Normal file is not stored after a failure`() = test {
        files.publishProblem = IOException("No space left")
        receiveFiles()
        val session = connect()
        session.receive(offer(1))
        until("failure") { session.transfers.jobs.value.singleOrNull()?.problem != null }
        files.publishProblem = null
        core.fail("receive_file", "rejected", "unavailable")
        session.transfers.retry()
        until("end") { session.transfers.recent.value.singleOrNull()?.result == TransferResult.Failed }
        assertTrue(session.titles.isEmpty())
    }

    @Test
    fun `Running transfer is cancelled through the core`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_file") { answer.await() }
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
    fun `Name never decides what a transfer holds`() = test {
        receiveFiles()
        val session = connect()
        listOffers(offer(1, TransferJob.BUNDLE_NAME, needsApproval = false))
        until("file") { session.titles == listOf(TransferJob.BUNDLE_NAME) }
        assertTrue(core.callsTo("unpack_clipboard_bundle").isEmpty())
        session.transfers.send(clip("hello").outgoing(), mac)
        session.transfers.send(listOf(outgoing(file("a.txt"))), mac)
        until("sent") { core.callsTo("send_file").size == 2 }
        assertEquals(listOf("clipboard", "file"), core.callsTo("send_file").map { it.text("content") })
    }

    @Test
    fun `Entered code waits for its content`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("receive_file") { answer.await() }
        val session = connect()
        endMeeting("transfer", "guest")
        until("notice") { "Connected to Laptop. The content arrives now." in notices }
        session.setAppVisible(false)
        assertEquals(setOf(BackgroundWork.OneTimeCode), session.need.value.work)
        listOffers(offer(1, "a.txt", "laptop", needsApproval = false))
        until("content") { session.transfers.running.value.isNotEmpty() }
        session.tick()
        assertEquals(setOf(BackgroundWork.Transfer), session.need.value.work)
        answer.completeExceptionally(FakeCore.failure("rejected", "expired"))
    }

    @Test
    fun `Content that never comes does not hold the connection`() = test {
        val session = connect()
        endMeeting("transfer", "guest")
        until("notice") { notices.isNotEmpty() }
        session.setAppVisible(false)
        clock.now += Duration.ofMinutes(2)
        session.tick()
        assertFalse(session.need.value.isServiceNeeded)
    }

    @Test
    fun `Used code sends its content to that device`() = test {
        answerCode()
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        assertFailsWith<SessionException> { session.codes.share(clip("second").outgoing()) }
        assertEquals(listOf("SENDCOPY1:abc", "123456", clock.now.plusSeconds(60)), session.codes.share.value!!.code.let { listOf(it.qr, it.code, it.expires) })
        endMeeting("transfer", "host", "123456")
        until("sent by code") { "Laptop received a.txt." in notices }
        assertEquals("laptop", core.callsTo("send_file").single().text("deviceId"))
        assertNull(session.codes.share.value)
    }

    @Test
    fun `Code ends after its time but not during a meeting`() = test {
        answerCode()
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        core.answer("meeting", """{"stage":"enter-number","purpose":"transfer","role":"host","deviceName":"Laptop","code":"123456"}""")
        meeting("enter-number", used("123456"), "transfer", "host")
        until("meeting") { session.meetings.current.value != null }
        clock.now += Duration.ofSeconds(64)
        session.tick()
        delay(20)
        assertNotNull(session.codes.share.value)
        // The core goes on with the meeting after a lost connection, and nothing shows it meanwhile.
        core.answer("meeting")
        core.emit("core-offline")
        core.emit("core-resync", """{"cause":"reconnected"}""")
        until("no meeting") { session.meetings.current.value == null && session.state.value == ConnectionState.Online }
        session.tick()
        delay(20)
        assertNotNull(session.codes.share.value)
        failMeeting("transfer", "wrong_number", "host", "123456")
        until("end") { session.codes.share.value == null && workFolders().isEmpty() }

        session.codes.share(listOf(outgoing(file("a.txt"))))
        clock.now += Duration.ofSeconds(62)
        session.tick()
        delay(20)
        assertNotNull(session.codes.share.value)
        clock.now += Duration.ofSeconds(2)
        session.tick()
        until("expiry") { session.codes.share.value == null && workFolders().isEmpty() && "The one-time code expired." in notices }
        until("hidden") { core.callsTo("hide_code").isNotEmpty() }
    }

    @Test
    fun `Code ends after its time also without a connection`() = test {
        answerCode()
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        core.emit("core-offline")
        until("offline") { session.state.value == ConnectionState.Reconnecting }
        clock.now += Duration.ofSeconds(64)
        session.tick()
        until("end") { session.codes.share.value == null && workFolders().isEmpty() }
    }

    @Test
    fun `Content of a used code belongs to its transfer`() = test {
        answerCode()
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_file") { answer.await() }
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        // The transfer is in the list before it is saved.
        val cancelling = launch(start = CoroutineStart.UNDISPATCHED) {
            session.transfers.jobs.first { it.isNotEmpty() }
            assertNull(session.codes.share.value)
            session.codes.cancel()
        }
        endMeeting("transfer", "host", "123456")
        cancelling.join()
        until("start") { core.callsTo("send_file").isNotEmpty() }
        delay(20)
        assertEquals("abc", File(core.callsTo("send_file").single().text("path")!!).readText())
        answer.complete(json("null"))
    }

    @Test
    fun `Next code waits until the content of an entered one is here`() = test {
        val answer = CompletableDeferred<JsonElement>()
        core.answer("receive_file") { answer.await() }
        val session = connect()
        endMeeting("transfer", "guest")
        until("notice") { notices.isNotEmpty() }
        assertFailsWith<SessionException> { session.meetings.enter("654321") }
        assertFailsWith<SessionException> { session.codes.share(clip("next").outgoing()) }
        listOffers(offer(1, "a.txt", "laptop", needsApproval = false))
        until("content") { session.transfers.running.value.isNotEmpty() }
        session.meetings.enter("654321")
        answer.completeExceptionally(FakeCore.failure("rejected", "expired"))
    }

    @Test
    fun `Next code waits until the last one has sent its content`() = test {
        answerCode()
        val answer = CompletableDeferred<JsonElement>()
        core.answer("send_file") { answer.await() }
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        endMeeting("transfer", "host", "123456")
        until("start") { core.callsTo("send_file").isNotEmpty() }
        assertFailsWith<SessionException> { session.codes.share(clip("next").outgoing()) }
        assertFailsWith<SessionException> { session.meetings.enter("654 321") }
        // The words are for a group, and only the core knows what a QR code is for.
        for (code in listOf(FakeCore.WORDS, "SENDCOPY1:123456")) session.meetings.enter(code)
        core.running = mapOf(session.transfers.jobs.value.single().id to RunProgress(0.0))
        session.tick()
        session.meetings.enter("654321")
        session.codes.share(clip("next").outgoing())
        answer.complete(json("null"))
    }

    @Test
    fun `Cancelled code ends only its own meeting`() = test {
        answerCode()
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        meeting("waiting", purpose = "transfer")
        until("meeting") { session.meetings.current.value != null }
        session.codes.cancel()
        until("hidden") { core.callsTo("hide_code").isNotEmpty() }
        delay(20)
        assertTrue(core.callsTo("cancel_meeting").isEmpty())
        session.codes.share(listOf(outgoing(file("a.txt"))))
        meeting("waiting", used("123456"), "transfer", "host")
        until("own meeting") { session.meetings.current.value?.code != null }
        session.codes.cancel()
        until("cancelled") { core.callsTo("cancel_meeting").size == 1 }
    }

    @Test
    fun `Setting that cannot be saved is not shown`() = test {
        val session = open()
        val obstacle = folder["data/settings.enc.tmp"].apply { mkdirs() }
        assertFailsWith<IOException> { session.changeSettings { it.copy(sendsCodes = true) } }
        assertFalse(session.settings.value.sendsCodes)
        obstacle.delete()
        session.changeSettings { it.copy(sendsCodes = true) }
        assertTrue(session.settings.value.sendsCodes)
    }

    @Test
    fun `Used code does not wait for ever`() = test {
        answerCode()
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        meeting("waiting", used("123456"), "transfer", "host")
        until("meeting") { session.meetings.current.value != null }
        clock.now += Duration.ofMinutes(10).plusSeconds(1)
        session.tick()
        until("end") { session.codes.share.value == null && workFolders().isEmpty() }
    }

    @Test
    fun `Failure of a code from another device keeps the own code`() = test {
        answerCode()
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        meeting("waiting", purpose = "transfer")
        failMeeting("transfer", "timeout")
        until("notice") { "why" in notices }
        assertNotNull(session.codes.share.value)
    }

    @Test
    fun `Late event about an earlier code does not give away the new content`() = test {
        answerCode("111111")
        val session = connect()
        session.codes.share(listOf(outgoing(file("old.txt"))))
        session.codes.cancel()
        answerCode("222222")
        session.codes.share(listOf(outgoing(file("new.txt"))))
        failMeeting("transfer", "timeout", "host", "111111")
        endMeeting("transfer", "host", "111111")
        until("failure") { "why" in notices }
        delay(20)
        assertEquals("222222", session.codes.share.value?.code?.code)
        assertTrue(core.callsTo("send_file").isEmpty())
    }

    @Test
    fun `Used code is not lost when the transfer cannot be saved`() = test {
        answerCode()
        val session = connect()
        session.codes.share(listOf(outgoing(file("a.txt"))))
        // A folder in the place of the temporary file lets the write fail.
        val obstacle = folder["data/open-transfers.enc.tmp"]
        assertTrue(obstacle.mkdir())
        endMeeting("transfer", "host", "123456")
        until("report") { notices.isNotEmpty() }
        assertNotNull(session.codes.share.value)
        assertTrue(obstacle.delete())
        session.tick()
        until("sent by code") { "Laptop received a.txt." in notices }
    }

    @Test
    fun `Waiting texts are answered one by one`() = test {
        val session = connect()
        for (i in 1..2) core.emit("text-waiting", """{"messageId":"$i","deviceId":"mac","deviceName":"Mac","text":"text $i"}""")
        until("texts") { session.textOffers.value == listOf(TextOffer("1", "text 1", "Mac"), TextOffer("2", "text 2", "Mac")) }
        core.answer("answer_text", """{"text":"text 2"}""")
        session.answerText(session.textOffers.value[1], accept = true)
        assertEquals(listOf("text 2"), session.titles)
        assertEquals("Mac", session.history.current.value.entries.single().origin)
        core.fail("answer_text", "rejected", "unavailable")
        assertFailsWith<CoreFailure> { session.answerText(session.textOffers.value[0], accept = false) }
        assertTrue(session.textOffers.value.isEmpty())
        assertEquals(listOf("2" to json("true"), "1" to json("false")), core.callsTo("answer_text").map { it.text("messageId") to it["accept"] })
    }

    @Test
    fun `Waiting texts hold the connection for an hour`() = test {
        val session = connect()
        for (i in 1..17) core.emit("text-waiting", """{"messageId":"$i","deviceId":"mac","deviceName":"Mac","text":"text $i"}""")
        // The core keeps as many.
        until("texts") { session.textOffers.value.map { it.id } == (2..17).map { "$it" } }
        session.setAppVisible(false)
        assertEquals(setOf(BackgroundWork.Offer), session.need.value.work)
        clock.now += Duration.ofHours(1)
        session.tick()
        assertFalse(session.need.value.isServiceNeeded)
        clock.now += Duration.ofSeconds(30)
        session.tick()
        until("rest") { session.state.value == ConnectionState.Disconnected }
        assertTrue(session.textOffers.value.isEmpty())
    }

    @Test
    fun `Declined text is told and an accepted one is not`() = test {
        connect()
        core.emit("text-answered", """{"messageId":"1","deviceId":"mac","deviceName":"Mac","accepted":true}""")
        core.emit("text-answered", """{"messageId":"1","deviceId":"mac","deviceName":"Mac","accepted":false}""")
        until("notice") { notices == listOf("Mac declined the text.") }
    }

    // Verification codes

    private val messages = setOf("sms")
    private fun notice(text: String = "Your code is 482913", key: String = "1", app: String = "sms") = PhoneNotice(key, app) { NoticeContent("Bank", text) }

    /** Finds a number at the end of a text. */
    private fun answerFindCode() = core.answer("find_code") { request ->
        val last = request.text("text")!!.substringAfterLast(' ')
        json(if (last.all(Char::isDigit)) """{"code":"$last"}""" else """{"code":null}""")
    }

    private suspend fun CoroutineScope.openForCodes(vararg members: String = arrayOf(macDevice)): RelaySession {
        answerFindCode()
        core.setDevices(members.toList())
        val session = connect()
        session.changeSettings { it.copy(sendsCodes = true, codeReceivers = setOf("mac")) }
        return session
    }

    /** A hidden phone rests until a code comes. */
    private suspend fun rest(session: RelaySession) {
        session.setAppVisible(false)
        clock.now += Duration.ofSeconds(30)
        session.tick()
        until("rest") { session.state.value == ConnectionState.Disconnected }
    }

    @Test
    fun `Code wakes a resting phone and it rests again`() = test {
        core.answer("send_code", """{"deviceId":"mac","state":"received","messageId":"1"}""")
        val session = openForCodes(macDevice, device("tab", "Tablet", "android"))
        rest(session)
        val attempt = CompletableDeferred<Unit>()
        core.attempt = attempt
        val sending = launch { session.autoSend.take(notice(), messages, "Messages") }
        until("attempt") { session.state.value == ConnectionState.Connecting }
        assertEquals(setOf(BackgroundWork.AutoSend), session.need.value.work)
        attempt.complete(Unit)
        sending.join()
        val sent = core.callsTo("send_code").single()
        assertEquals(listOf("mac", "482913", "Bank", "Messages"), listOf("deviceId", "code", "source", "app").map(sent::text))
        assertEquals(CoreLane.Own to CoreLane.Local, core.lanes["send_code"] to core.lanes["find_code"])
        // An app shows the same notification again and again.
        session.autoSend.take(notice(), messages, "Messages")
        assertEquals(1, core.callsTo("send_code").size)
        // At once, because the next code needs a connection that surely works.
        session.tick()
        until("rest") { session.state.value == ConnectionState.Disconnected }
        assertTrue(folder.root.walk().filter { it.isFile }.none { it.holds("482913") })
        assertTrue(notices.isEmpty() && session.titles.isEmpty())
    }

    @Test
    fun `Nothing is sent without a code, a computer or the wish of the user`() = test {
        val session = openForCodes()
        session.autoSend.take(notice("See you tomorrow"), messages, "Messages")
        session.autoSend.take(notice(key = "2", app = "chat"), messages, "Messages")
        session.changeSettings { it.copy(sendsCodes = false) }
        // Without the wish of the user nobody even reads the text.
        assertNull(session.autoSend.take(PhoneNotice("3", "sms") { error("It was read.") }, messages, "Messages"))
        assertEquals(1, core.callsTo("find_code").size)
        session.changeSettings { it.copy(sendsCodes = true) }
        session.disconnect()
        session.autoSend.take(notice(), messages, "Messages")
        assertTrue(core.callsTo("send_code").isEmpty())
        assertEquals(1, core.connections)
    }

    @Test
    fun `Computer that is not reachable is tried for one minute`() = test {
        core.fail("send_code", "rejected", "offline")
        val session = openForCodes()
        rest(session)
        val sending = async { session.autoSend.take(notice(), messages, "Messages") }
        until("first attempt") { core.callsTo("send_code").size == 1 }
        delay(20)
        clock.now += Duration.ofSeconds(3)
        session.tick()
        until("second attempt") { core.callsTo("send_code").size == 2 }
        delay(20)
        assertTrue(sending.isActive)
        clock.now += Duration.ofSeconds(57)
        session.tick()
        assertEquals(true, sending.await()?.isLost)
        assertEquals(2 to emptyList<String>(), core.callsTo("send_code").size to notices.toList())
        session.tick()
        assertFalse(session.need.value.isConnectionNeeded)
    }

    @Test
    fun `Computer that is chosen during the recognition gets no earlier code`() = test {
        core.answer("send_code", """{"state":"received"}""")
        val session = openForCodes(macDevice, device("pc", "PC", "windows"))
        val recognition = CompletableDeferred<JsonElement>()
        core.answer("find_code") { recognition.await() }
        val sending = async { session.autoSend.take(notice(), messages, "Messages") }
        until("recognition") { core.callsTo("find_code").isNotEmpty() }
        session.changeSettings { it.copy(codeReceivers = setOf("pc")) }
        recognition.complete(json("""{"code":"482913"}"""))
        session.tick()
        sending.await()
        assertTrue(core.callsTo("send_code").isEmpty())
    }

    @Test
    fun `Notifications are recognized in the order of their arrival`() = test {
        core.answer("send_code", """{"state":"received"}""")
        val session = openForCodes()
        val slow = CompletableDeferred<Unit>()
        core.answer("find_code") { request ->
            val text = request.text("text")!!
            if (text == "long 1111") slow.await()
            json("""{"code":"${text.takeLast(4)}"}""")
        }
        val old = launch { session.autoSend.take(PhoneNotice("1", "sms") { NoticeContent("Bank", "short 1111", "long 1111") }, messages, "Messages") }
        until("first one") { core.callsTo("find_code").size == 2 }
        val new = launch { session.autoSend.take(notice("now 2222"), messages, "Messages") }
        delay(20)
        assertTrue(core.callsTo("send_code").isEmpty())
        slow.complete(Unit)
        until("both") { session.tick(); old.isCompleted && new.isCompleted }
        assertEquals("2222", core.callsTo("send_code").last().text("code"))
    }

    @Test
    fun `Waiting code goes nowhere when the user takes the permission back`() = test {
        val changes = listOf<suspend (RelaySession) -> Unit>(
            { session -> session.changeSettings { it.copy(sendsCodes = false) } }, { session -> session.changeSettings { it.copy(codeReceivers = emptySet()) } }, { it.disconnect() },
        )
        val offline = device("mac", "Mac", "macos", false)
        val session = openForCodes(offline)
        for ((i, change) in changes.withIndex()) {
            val sending = async { session.autoSend.take(notice(key = "$i"), messages, "Messages") }
            delay(20)
            assertTrue(sending.isActive)
            change(session)
            session.tick()
            assertEquals(false, sending.await()?.isLost, "Nobody wants it any more.")
            core.changeDevices(listOf(macDevice))
            delay(20)
            session.tick()
            core.changeDevices(listOf(offline))
            delay(20)
            session.changeSettings { it.copy(sendsCodes = true, codeReceivers = setOf("mac")) }
        }
        assertTrue(core.callsTo("send_code").isEmpty())
    }

    @Test
    fun `Code waits for a computer that comes back`() = test {
        core.answer("send_code", """{"deviceId":"mac","state":"unconfirmed","messageId":"1"}""")
        val session = openForCodes(device("mac", "Mac", "macos", false))
        val sending = launch { session.autoSend.take(notice(), messages, "Messages") }
        delay(20)
        assertTrue(core.callsTo("send_code").isEmpty())
        core.changeDevices(listOf(macDevice))
        until("computer") { session.devices.list.value.group!!.members[0].isOnline }
        session.tick()
        // Without a receipt it may be there, so it is not sent again.
        sending.join()
        assertEquals(1, core.callsTo("send_code").size)
    }

    @Test
    fun `Test code tells what each computer answered`() = test {
        core.answer("send_code") {
            if (it.text("deviceId") == "pc") throw FakeCore.failure("rejected", "offline") else json("""{"state":"unconfirmed"}""")
        }
        val session = openForCodes(macDevice, device("pc", "PC", "windows", false), device("tab", "Tablet", "android"))
        session.changeSettings { it.copy(codeReceivers = setOf("mac", "pc")) }
        assertEquals(listOf(TestAnswer("Mac", Delivery.Unconfirmed), TestAnswer("PC", Delivery.Offline)), session.autoSend.test())
        session.changeSettings { it.copy(codeReceivers = emptySet()) }
        assertFailsWith<SessionException> { session.autoSend.test() }
    }

    @Test
    fun `Computer that left the group is chosen no more`() = test {
        val session = openForCodes()
        core.changeDevices(listOf(device("pc", "PC", "windows")))
        until("forgotten") { session.settings.value.codeReceivers.isEmpty() }
        core.changeDevices(listOf(macDevice))
        until("back") { session.devices.list.value.group!!.members[0].id == "mac" }
        assertTrue(session.settings.value.codeReceivers.isEmpty())
    }

    @Test
    fun `Shared content is sent and only its text and images are remembered`() = test {
        files.png = ByteBuffer.allocate(24).putLong(0x89504E470D0A1A0AuL.toLong()).putLong(0).putInt(10).putInt(10).array()
        val session = connect()
        val content = SharedContent("look", files = listOf("image/jpeg", "application/pdf").mapIndexed { i, type -> SharedFile("test:${file("$i").path}", "$i", type, null) })
        session.send(content, mac)
        until("sent") { session.transfers.jobs.value.isEmpty() }
        assertEquals(setOf("0", "1", TransferJob.BUNDLE_NAME), core.callsTo("send_file").map { it.text("name") }.toSet())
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
