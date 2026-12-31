package com.sendcopy.presentation

import com.sendcopy.domain.AppVersion
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipKind
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.domain.MeetingStage
import com.sendcopy.domain.NoticeContent
import com.sendcopy.domain.PhoneNotice
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.TransferJob
import com.sendcopy.session.AppRelease
import com.sendcopy.session.Appearance
import com.sendcopy.session.FakeCore
import com.sendcopy.session.FakeCore.Companion.device
import com.sendcopy.session.MemorySecrets
import com.sendcopy.session.RelaySession
import com.sendcopy.session.RunProgress
import com.sendcopy.session.SessionException
import com.sendcopy.session.SessionOptions
import com.sendcopy.session.TempFolder
import com.sendcopy.session.TestClock
import com.sendcopy.session.TestFiles
import com.sendcopy.session.json
import com.sendcopy.session.until
import java.time.Duration
import java.util.Locale
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive

/** What the screens and notifications show, and what the user's actions do. The core is a fake one. */
class PresentationTest {
    private class FakeClipboard : Clipboard {
        var content: ClipEntry? = null
        var shared: SharedContent? = null
        var isBlocked = false
        override var confirmsCopies = false
        override suspend fun write(entry: ClipEntry) {
            if (isBlocked) throw SessionException("The clipboard is not available.")
            content = entry
        }
        override suspend fun read() = shared
        override suspend fun readNew() = shared.also { skipNew() }
        override fun skipNew() {
            shared = null
        }
    }

    private val folder = TempFolder()
    private val files = TestFiles(folder["Download"])
    private val clock = TestClock()
    private val core = FakeCore()
    private val clipboard = FakeClipboard()
    private val access = MutableStateFlow(CodeAccess())
    private val models = mutableListOf<AppModel>()
    private val standardLocale = Locale.getDefault()

    @BeforeTest
    fun setLocale() = Locale.setDefault(Locale.US)

    @AfterTest
    fun clean() {
        Locale.setDefault(standardLocale)
        folder.close()
    }

    private fun test(body: suspend CoroutineScope.() -> Unit) = runBlocking {
        try {
            body()
        } finally {
            for (model in models) model.close()
        }
    }

    private suspend fun CoroutineScope.open(updater: Updater? = null): AppModel {
        val session = RelaySession.open(SessionOptions(folder["data"], "Phone"), MemorySecrets(), files, this, core, clock) { ByteArray(32) }
        return AppModel(session, clipboard, this, clock, updater, access).also {
            models += it
            it.setVisible(true)
        }
    }

    private suspend fun CoroutineScope.connect() = open().also {
        it.devices.useOwnRelay(true)
        it.devices.typeServer("https://Relay.example/")
        it.devices.connect()
        until("connection") { it.devices.connection.value.isOnline && it.activity.current.value == null }
    }

    private val mac = device("mac", "Mac", "macos")
    private val pc = device("pc", "PC", "windows", false)

    /** A phone in a group with a Mac that is online and a PC that is offline. */
    private suspend fun CoroutineScope.pair(): AppModel {
        core.setDevices(listOf(mac, pc))
        val model = connect()
        until("devices") { (model.devices.group.value as? GroupUi.Member)?.peers?.size == 2 }
        return model
    }

    /** What the core tells about a meeting, with the event and with the command. */
    private fun meet(stage: String, more: String = "", purpose: String = "join", role: String = "guest") {
        val meeting = """{"stage":"$stage","purpose":"$purpose","role":"$role"$more}"""
        core.answer("meeting", if (stage == "done") "null" else meeting)
        core.emit("meeting", meeting)
    }

    private fun uuid(id: Int) = "00000000-0000-0000-0000-00000000000$id"
    private fun offer(id: Int, name: String = "a.txt", content: String = "file") =
        """{"transferId":"${uuid(id)}","fileName":"$name","fileSize":1536,"senderDeviceId":"mac","senderDeviceName":"Mac","content":"$content","needsApproval":true}"""

    private fun listOffers(vararg offers: String) {
        core.answer("pending_offers", offers.joinToString(",", "[", "]"))
        core.emit("offers-changed")
    }

    private fun shared(name: String, text: String = "abc") = SharedFile("test:${folder[name].apply { writeText(text) }.path}", name, null, null)

    private suspend fun AppModel.add(vararg texts: String) {
        for (text in texts) {
            clipboard.shared = SharedContent(text)
            history.addFromClipboard()
            until("item $text") { titles.firstOrNull { it == text } != null }
        }
    }
    private val AppModel.titles get() = history.state.value.rows.map { it.title }
    private fun AppModel.id(title: String) = history.state.value.rows.first { it.title == title }.id
    private val AppModel.message get() = activity.message.value?.text

    @Test
    fun `First start leads to the relay`() = test {
        assertEquals(Section.Settings, open().section.value)
    }

    @Test
    fun `Button adds the clipboard to the history`() = test {
        val model = open()
        assertNotNull(model.history.state.value.emptyText)
        model.history.addFromClipboard()
        until("empty clipboard") { model.message == "The clipboard is empty." }
        model.add("one", "two")
        assertEquals(listOf("two", "one"), model.titles)
        assertEquals("Text · Phone" to "now", model.history.state.value.rows[0].let { it.detail to it.age })

        clipboard.shared = SharedContent(files = listOf(shared("a.pdf")))
        model.history.addFromClipboard()
        until("refusal") { model.message.orEmpty().startsWith("Only text and images") }
        assertEquals(2, model.titles.size)
    }

    @Test
    fun `Search and filter share one list`() = test {
        val model = open()
        model.add("İzmir", "Ankara", "izin")
        model.history.search(" iz ")
        until("search") { model.titles == listOf("izin", "İzmir") }
        model.history.filter(ClipKind.Image)
        until("filter") { model.history.state.value.let { it.rows.isEmpty() && it.emptyText == "No matches" } }
        assertTrue(model.history.state.value.canClear)
    }

    @Test
    fun `Pinned item stays on top and survives clearing`() = test {
        val model = open()
        model.add("a", "b")
        model.history.togglePin(model.id("a"))
        until("pin") { model.titles == listOf("a", "b") && model.history.state.value.rows[0].isPinned }
        model.history.clear()
        until("cleared") { model.titles == listOf("a") }
        assertEquals("History cleared. Pinned items stay.", model.message)
        model.add(*Array(9) { "$it" })
        for (i in 0..8) model.history.togglePin(model.id("$i"))
        until("limit") { model.message.orEmpty().startsWith("Pinned items are limited to 9 and 32 MB.") }
        until("nine pins") { model.history.state.value.rows.count { it.isPinned } == 9 }
    }

    @Test
    fun `Age follows the clock`() = test {
        val model = open()
        model.add("a")
        clock.now += Duration.ofMinutes(61)
        model.tick()
        until("age") { model.history.state.value.rows[0].age == "1 hr" }
    }

    @Test
    fun `Copied pairing code stays out of the history`() = test {
        val model = open()
        model.history.copyCode("one-two-three-four")
        until("copy") { clipboard.content != null }
        assertEquals("one-two-three-four", clipboard.content?.title)
        assertEquals(true, clipboard.content?.isSensitive)
        assertTrue(model.titles.isEmpty())
    }

    @Test
    fun `Private content stays out of the history also with the button`() = test {
        val model = open()
        clipboard.shared = SharedContent("one-two-three-four", isSensitive = true)
        model.history.addFromClipboard()
        until("refusal") { model.message == "This content is marked as private, so it stays out of the history." }
        assertTrue(model.titles.isEmpty())
    }

    @Test
    fun `Copy puts the item on the clipboard`() = test {
        val model = open()
        clipboard.shared = SharedContent("plain", "<b>plain</b>")
        model.history.addFromClipboard()
        until("item") { model.titles.size == 1 }
        val id = model.id("plain")
        model.history.copy(id)
        until("message") { model.message == "Copied to the clipboard." }
        assertEquals(ClipKind.RichText, clipboard.content?.kind)

        // Android shows its own message.
        clipboard.confirmsCopies = true
        model.activity.shown(model.activity.message.value!!)
        model.history.copy(id, isPlain = true)
        until("plain copy") { clipboard.content?.parts == listOf(ClipPart.text("plain")) }
        delay(20)
        assertNull(model.message)
        clipboard.isBlocked = true
        model.history.copy(id)
        until("problem") { model.message == "The clipboard is not available." }
    }

    @Test
    fun `Open item shows a safe preview and closes when it is deleted`() = test {
        val model = open()
        clipboard.shared = SharedContent("€".repeat(50_000))
        model.history.addFromClipboard()
        until("item") { model.titles.size == 1 }
        val id = model.history.state.value.rows[0].id
        model.history.open(id)
        until("preview") { model.history.detail.value != null }
        val preview = assertIs<Preview.Text>(model.history.detail.value?.preview)
        assertTrue(preview.isCut && preview.text.all { it == '€' })
        model.history.delete(id)
        until("closed") { model.history.detail.value == null }
        assertNull(model.history.entry(id))
    }

    @Test
    fun `Connection button stops a connection that is tried again`() = test {
        val model = open()
        assertEquals(ConnectionUi("Not connected", isOnline = false, isWanted = false), model.devices.connection.value)
        model.devices.useOwnRelay(true)
        model.devices.typeServer("relay.example")
        model.devices.connect()
        until("refused address") { "https://" in model.message.orEmpty() && model.activity.current.value == null }
        assertFalse(model.devices.connection.value.isWanted)

        val connected = pair()
        connected.devices.disconnect()
        until("disconnected") { connected.devices.connection.value.text == "Not connected" && connected.activity.current.value == null }
        core.problem = FakeCore.failure("timeout")
        connected.devices.connect()
        until("next attempts") { connected.message == "why" && connected.activity.current.value == null }
        assertEquals(ConnectionUi("Offline. SendCopy tries again.", isOnline = false, isWanted = true), connected.devices.connection.value)
        connected.devices.disconnect()
        until("no more attempts") { connected.devices.connection.value == ConnectionUi("Not connected", isOnline = false, isWanted = false) }
    }

    @Test
    fun `Server field shows the address that is used`() = test {
        val model = connect()
        assertEquals("https://relay.example" to "relay.example", model.devices.serverInput.value to model.devices.relayName.value)
        assertEquals("Connected.", model.message)
    }

    @Test
    fun `Group and devices follow the session`() = test {
        val model = connect()
        until("no group") { model.devices.group.value == GroupUi.None }
        core.setDevices(emptyList())
        model.devices.createGroup()
        until("group") { model.devices.group.value == GroupUi.Member(emptyList()) && model.activity.current.value == null }
        core.setDevices()
        model.devices.leaveGroup()
        until("left") { model.devices.group.value == GroupUi.None }
        core.emit("core-offline")
        until("unknown") { model.devices.group.value == GroupUi.Unknown() }
    }

    @Test
    fun `Group that stands still says why`() = test {
        val model = connect()
        suspend fun problem(warning: String): String {
            core.changeDevices(listOf(mac))
            until("no problem") { (model.devices.group.value as? GroupUi.Member)?.problem == null }
            core.setDevices(listOf(mac), isStopped = true, warning = warning)
            core.emit("devices-changed")
            until("problem $warning") { (model.devices.group.value as? GroupUi.Member)?.problem != null }
            return (model.devices.group.value as GroupUi.Member).problem!!
        }
        assertEquals("Checking the group…", problem("null"))
        assertTrue(problem("""{"deviceName":"Mac"}""").startsWith("Mac knows a different version of this group"))
        assertTrue(problem("{}").startsWith("The devices of this group do not agree"))
    }

    @Test
    fun `Group can be forgotten when the relay does not answer`() = test {
        val model = pair()
        core.fail("leave_group", "timeout")
        model.devices.leaveGroup()
        until("question") { model.devices.question.value?.text == "Forget the group only on this device?" && model.activity.current.value == null }
        model.devices.answer(false)
        until("no question") { model.devices.question.value == null }
        assertTrue(core.callsTo("forget_group").isEmpty())
        model.devices.leaveGroup()
        until("question again") { model.devices.question.value != null && model.activity.current.value == null }
        core.answer("forget_group") { core.setDevices(); json("null") }
        model.devices.answer(true)
        until("forgotten") { model.devices.group.value == GroupUi.None && model.devices.question.value == null }
    }

    @Test
    fun `Group can also be forgotten while the relay is away`() = test {
        val model = pair()
        core.emit("core-offline")
        until("offer") { model.devices.group.value == GroupUi.Unknown(canForget = true) }
        model.devices.forgetGroup()
        until("question") { model.devices.question.value?.button == "Forget" }
        core.answer("forget_group") { core.setDevices(); json("null") }
        model.devices.answer(true)
        until("forgotten") { model.devices.group.value == GroupUi.Unknown() && model.message == "This phone forgot the group." }
    }

    @Test
    fun `Damaged keys need an answer`() = test {
        core.problem = FakeCore.failure("rejected", "state_damaged")
        val model = open()
        model.devices.connect()
        until("question") { model.devices.question.value?.button == "Start again" && model.activity.current.value == null }
        model.devices.answer(false)
        until("no connection") { model.devices.question.value == null && !model.devices.connection.value.isWanted }
        model.devices.connect()
        until("question again") { model.devices.question.value != null && model.activity.current.value == null }
        core.problem = null
        model.devices.answer(true)
        until("connection") { model.devices.connection.value.isOnline && model.devices.question.value == null }
        assertTrue(core.connected.last().reset)
    }

    @Test
    fun `Guest is led through the meeting`() = test {
        val model = connect()
        model.devices.typeWord(0, "one two three four")
        core.answer("meeting", """{"stage":"waiting","purpose":"join","role":"guest"}""")
        model.devices.joinGroup()
        until("waiting") { model.meetings.state.value?.title == "Waiting for the other device…" && model.activity.current.value == null }
        assertEquals("one-two-three-four", (core.callsTo("enter_code").single()["code"] as JsonPrimitive).content)
        // The words are not needed any more, and the user has to see the meeting.
        assertTrue(model.devices.pairingInputs.all { it.value.isEmpty() })
        assertEquals(Section.Devices, model.section.value)

        model.setVisible(false)
        meet("show-number", ""","number":"012345"""")
        until("alert") { model.notifications.alerts.value.singleOrNull()?.let { it.section == Section.Devices && it.title == "Your other device is ready" } == true }
        // A notification can be on the lock screen.
        assertFalse("012" in "${model.notifications.alerts.value} ${model.notifications.service.value}")
        model.setVisible(true)
        assertEquals("012 345" to true, model.meetings.state.value?.let { it.title to it.canCancel })
        meet("confirm")
        until("question") { model.meetings.state.value?.stage == MeetingStage.Confirm }
        model.meetings.confirm()
        meet("finishing")
        until("finishing") { model.meetings.state.value?.let { it.title to it.canCancel } == "Connecting the devices…" to false }
        core.setDevices(listOf(mac))
        meet("done", ""","deviceId":"mac","deviceName":"Mac","platform":"macos"""")
        until("group") { model.meetings.state.value == null && model.message == "This phone is now in a group with Mac." }
        assertEquals(1, core.callsTo("confirm_number").size)
    }

    @Test
    fun `Host types the number of the other device`() = test {
        val model = pair()
        core.answer("join_requests", """[{"meetingId":"m1"}]""")
        core.emit("requests-changed")
        until("request") { model.meetings.requests.value == listOf("m1") }
        model.setVisible(false)
        until("alert") { model.notifications.alerts.value.singleOrNull()?.let { it.actions.isEmpty() && it.section == Section.Devices && !it.isNews } == true }
        model.setVisible(true)
        core.answer("join_requests", "[]")
        core.answer("meeting", """{"stage":"enter-number","purpose":"join","role":"host","deviceName":"Tablet"}""")
        model.meetings.open("m1")
        until("question") { model.meetings.state.value?.title == "Type the number that Tablet shows" && model.activity.current.value == null }
        model.meetings.typeNumber("123 45")
        delay(20)
        assertFalse(model.meetings.canEnterNumber.value)
        model.meetings.typeNumber("123 456")
        until("button") { model.meetings.canEnterNumber.value }
        core.answer("meeting", """{"stage":"finishing","purpose":"join","role":"host"}""")
        model.meetings.enterNumber()
        until("accepted") { model.meetings.state.value?.title == "The number is right. Confirm it on the other device now." }
        assertEquals("123456", (core.callsTo("enter_number").single()["number"] as JsonPrimitive).content)
        assertEquals("", model.meetings.numberInput.value)
        model.meetings.cancel()
        until("cancelled") { core.callsTo("cancel_meeting").size == 1 }
    }

    @Test
    fun `Code of the group is shown until a device has joined`() = test {
        core.answer("show_group_code", """{"qr":"SENDCOPY1:abc","code":"one-two-three-four","validitySeconds":120}""")
        val model = pair()
        model.meetings.showGroupCode()
        until("code") { model.meetings.groupCode.value == GroupCodeUi("SENDCOPY1:abc", "one-two-three-four") }
        // A scanned code needs no number.
        meet("finishing", role = "host")
        until("finishing") { model.meetings.state.value?.let { it.title to it.canCancel } == "Connecting the devices…" to true }
        core.setDevices(listOf(mac, pc, device("tab", "Tablet", "android")))
        meet("done", ""","deviceId":"tab","deviceName":"Tablet","platform":"android"""", role = "host")
        core.emit("member-added", """{"deviceId":"tab","deviceName":"Tablet","addedBy":null}""")
        until("new device") { model.devices.newcomers.value == listOf(NewcomerRow("tab", "Tablet joined your group.", canUndo = true)) }
        assertNull(model.meetings.groupCode.value)
        core.answer("undo_join") { core.setDevices(listOf(mac, pc)); json("null") }
        model.devices.undo("tab")
        until("undone") { model.devices.newcomers.value.isEmpty() && model.message == "Tablet was removed." }
    }

    @Test
    fun `Device of another member is only told`() = test {
        val model = pair()
        core.setDevices(listOf(mac, pc, device("tab", "Tablet", "android")))
        core.emit("member-added", """{"deviceId":"tab","deviceName":"Tablet","addedBy":"Mac"}""")
        until("new device") { model.devices.newcomers.value == listOf(NewcomerRow("tab", "Tablet joined your group. Mac added it.", canUndo = false)) }
        model.setVisible(false)
        until("news") { model.notifications.alerts.value.singleOrNull()?.isNews == true }
        model.setVisible(true)
        model.devices.dismiss("tab")
        until("seen") { model.devices.newcomers.value.isEmpty() }
        assertTrue(core.callsTo("undo_join").isEmpty())
    }

    private fun office(isOnline: Boolean = true, rule: String = "ask", tag: String = "") = device("pc2", "Office", "windows", isOnline, ""","rule":"$rule","tag":"$tag"""")

    @Test
    fun `Known device is saved, tagged and chosen`() = test {
        core.setDevices(listOf(mac, pc), contacts = listOf(office(), device("x", "Other", "linux")))
        val model = connect()
        until("suggestions") { model.known.state.value.suggestions.map { it.name } == listOf("Office", "Other") }
        model.known.dismiss("x")
        until("dismissed") { model.known.state.value.suggestions.size == 1 }
        // The Mac is in the group, so it is not in this list.
        core.setDevices(listOf(mac, pc), listOf(mac, office()))
        model.known.save("pc2")
        until("saved") { model.known.state.value.rows.size == 1 && model.activity.current.value == null }
        val row = model.known.state.value.rows.single()
        assertEquals("Windows" to true, row.peer.detail to row.peer.isOnline)

        model.known.open("pc2")
        until("settings") { model.known.opened.value == row }
        core.setDevices(listOf(mac, pc), listOf(mac, office(rule = "allow", tag = "Studio")))
        model.known.saveTag("Studio")
        until("tag") { model.known.opened.value?.tag == "Studio" && model.activity.current.value == null }
        assertEquals(listOf("Studio", "Family", "Work", "Friends"), model.known.state.value.tags)
        assertEquals(DeviceRule.Allow, model.known.opened.value!!.rule)
        model.send.begin(SharedContent("look"))
        until("choice") { model.send.state.value?.peers?.map { it.name } == listOf("Mac", "PC", "Office") }
    }

    @Test
    fun `New code brings back a suggestion`() = test {
        core.setDevices(contacts = listOf(device("x", "Other", "linux")))
        val model = connect()
        until("suggestion") { model.known.state.value.suggestions.size == 1 }
        model.known.dismiss("x")
        until("dismissed") { model.known.state.value.suggestions.isEmpty() }
        meet("done", ""","deviceId":"x","deviceName":"Other","platform":"linux"""", purpose = "transfer")
        until("suggestion again") { model.known.state.value.suggestions.size == 1 }
    }

    @Test
    fun `Known device can be chosen without a group`() = test {
        core.setDevices(saved = listOf(office(isOnline = false)))
        val model = connect()
        until("list") { model.known.state.value.rows.singleOrNull()?.peer?.detail == "Windows · offline, or it has not saved this phone" }
        model.send.begin(SharedContent(files = listOf(shared("a.txt"))))
        until("hint") { model.send.state.value?.hint == "No other device is online. Open SendCopy there." }
        core.changeDevices(saved = listOf(office()))
        until("choice") { model.send.state.value?.let { it.hint == null && it.peers.single().isOnline } == true }
        model.send.sendTo("pc2")
        until("sent") { core.callsTo("send_file").size == 1 }
        assertEquals(json("\"pc2\""), core.callsTo("send_file").single()["deviceId"])
    }

    @Test
    fun `Relay of SendCopy is the standard`() = test {
        val model = open()
        assertFalse(model.devices.usesOwnRelay.value)
        model.devices.connect()
        until("connection") { model.devices.connection.value.isOnline && model.activity.current.value == null }
        assertEquals("SendCopy" to "", model.devices.relayName.value to model.devices.serverInput.value)
    }

    @Test
    fun `Settings change the name, the look and the clipboard`() = test {
        val model = pair()
        model.settings.typeName("Pocket")
        until("other name") { model.settings.canRename.value }
        model.settings.rename()
        until("renamed") { !model.settings.canRename.value && model.activity.current.value == null }
        model.settings.appearance(Appearance.Dark)
        until("dark") { model.settings.state.value.appearance == Appearance.Dark }

        core.emit("text", """{"messageId":"1","deviceName":"Mac","text":"from Mac"}""")
        until("copied") { clipboard.content?.title == "from Mac" }
        clipboard.shared = SharedContent("private")
        model.history.noticeClipboard()
        until("ignored") { clipboard.shared == null }
        model.settings.shareCopies(true)
        until("setting") { model.settings.state.value.sharesCopies }
        clipboard.shared = SharedContent("for all")
        model.history.noticeClipboard()
        until("sent") { core.callsTo("send_text_to_group").size == 1 }
        assertEquals(listOf("for all", "from Mac"), model.titles)
    }

    @Test
    fun `Failed action shows its message and keeps the input`() = test {
        val model = connect()
        core.fail("enter_code", "rejected")
        assertFalse(model.devices.canJoin.value)
        model.devices.typeWord(0, "wrong code of nobody")
        until("button") { model.devices.canJoin.value }
        model.devices.joinGroup()
        until("message") { model.message == "why" && model.activity.current.value == null }
        assertEquals(listOf("wrong", "code", "of", "nobody"), model.devices.pairingInputs.map { it.value })
        core.answer("enter_code")
        model.devices.joinGroup()
        until("asked") { model.devices.pairingInputs.all { it.value.isEmpty() } }
    }

    @Test
    fun `Code is typed into four boxes or scanned`() = test {
        val model = connect()
        assertEquals(1, model.devices.typeWord(0, "River "))
        assertEquals(null, model.devices.typeWord(1, "stone"))
        delay(20)
        assertFalse(model.devices.canJoin.value)
        model.devices.joinGroup()
        model.meetings.scanned("https://example.com")
        until("message") { model.message == "This is not a QR code of SendCopy." }
        assertEquals(listOf("river", "stone", "", ""), model.devices.pairingInputs.map { it.value })
        assertTrue(core.callsTo("enter_code").isEmpty())
        // Only the core knows whether it is a group or a file.
        model.meetings.scanned("SENDCOPY1:AbC")
        until("entered") { core.callsTo("enter_code").singleOrNull()?.get("code") == json("\"SENDCOPY1:AbC\"") }
    }

    @Test
    fun `Equal messages are shown twice, and a new one is not lost`() = test {
        val activity = open().activity
        activity.note("a")
        val first = activity.message.value!!
        activity.note("a")
        assertNotEquals(first, activity.message.value)
        activity.shown(first)
        assertEquals("a", activity.message.value?.text)
        activity.shown(activity.message.value!!)
        assertNull(activity.message.value)
    }

    @Test
    fun `Shared content waits for a device`() = test {
        val model = pair()
        model.send.begin(SharedContent("look", files = listOf(shared("a.txt"))))
        until("question") { model.send.state.value != null }
        val question = model.send.state.value!!
        assertEquals(listOf("a.txt", null, false), listOf(question.title, question.hint, question.canUseCode))
        assertEquals(listOf("macOS", "Windows · offline"), question.peers.map { it.detail })
        model.send.sendTo("pc")
        assertNotNull(model.send.state.value)
        model.send.sendTo("mac")
        until("sent") { core.callsTo("send_file").size == 2 }
        until("closed") { model.send.state.value == null }
        until("text in the history") { model.titles == listOf("look") }
    }

    @Test
    fun `Failed send asks again`() = test {
        val model = pair()
        model.send.begin(SharedContent(files = listOf(shared("empty", ""))))
        until("question") { model.send.state.value != null }
        model.send.sendTo("mac")
        until("message") { model.message == "empty cannot be sent. The file is empty." }
        until("question again") { model.send.state.value?.title == "empty" }
        model.send.cancel()
        until("cancelled") { model.send.state.value == null }
        assertTrue(core.callsTo("send_file").isEmpty())
    }

    @Test
    fun `Question explains why there is no device`() = test {
        val model = open()
        model.send.begin(SharedContent("a"))
        until("no relay") { model.send.state.value?.hint == "Connect to a relay in Settings first." && !model.send.state.value!!.canUseCode }
        model.devices.typeServer("https://relay.example")
        model.devices.connect()
        until("no group") { model.send.state.value?.hint.orEmpty().startsWith("This phone is not in a group.") && model.send.state.value!!.canUseCode }
        model.send.begin(SharedContent())
        until("nothing") { model.message == "There is nothing to send." }
    }

    @Test
    fun `One-time code shows the time that is left`() = test {
        core.answer("create_one_time_code", """{"qr":"SENDCOPY1:abc","code":"123456","validitySeconds":60}""")
        val model = connect()
        model.add("hello")
        model.send.begin(model.history.entry(model.id("hello"))!!)
        until("question") { model.send.state.value?.canUseCode == true }
        model.send.sendByCode()
        until("code") { model.transfers.share.value == ShareUi("123 456", "SENDCOPY1:abc", "hello", "Expires in 60 s") }
        clock.now += Duration.ofMillis(18_500)
        model.tick()
        until("countdown") { model.transfers.share.value?.countdown == "Expires in 42 s" }
        model.transfers.cancelShare()
        until("cancelled") { model.transfers.share.value == null }
    }

    @Test
    fun `Entered code needs six digits`() = test {
        val model = connect()
        model.transfers.typeCode("123 45")
        delay(20)
        assertFalse(model.transfers.canClaim.value)
        model.transfers.typeCode("123 456")
        until("button") { model.transfers.canClaim.value }
        core.answer("meeting", """{"stage":"waiting","purpose":"transfer","role":"guest"}""")
        model.transfers.claim()
        until("empty field") { model.transfers.codeInput.value.isEmpty() }
        assertEquals(json("\"123456\""), core.callsTo("enter_code").single()["code"])
        until("meeting") { model.meetings.state.value?.let { it.purpose to it.title } == MeetingPurpose.Transfer to "Connecting to the other device…" }
        assertEquals(Section.Transfers, model.section.value)
    }

    @Test
    fun `Offer becomes a transfer that can be retried and discarded`() = test {
        val receiving = CompletableDeferred<JsonElement>()
        core.answer("receive_file") { receiving.await() }
        val model = connect()
        // The name is made to look like a PDF.
        listOffers(offer(1, "invoice\\u202Efdp.apk"), offer(2, content = "clipboard"), offer(3, TransferJob.BUNDLE_NAME))
        until("offers") { model.transfers.state.value.incomingCount == 3 }
        val offers = model.transfers.state.value.offers
        assertEquals(listOf("invoicefdp.apk", "Incoming clipboard", TransferJob.BUNDLE_NAME), offers.map { it.title })
        assertEquals(listOf(false, true, false), offers.map { it.isClipboard })
        assertEquals("Mac · 1.5 KB", offers[0].detail)

        model.transfers.accept(uuid(1))
        until("running") { model.transfers.state.value.rows.singleOrNull()?.phase == TransferPhase.Running }
        assertEquals("From Mac · Starting" to 2, model.transfers.state.value.let { it.rows[0].detail to it.incomingCount })
        receiving.completeExceptionally(FakeCore.failure("io"))
        until("stopped") { model.transfers.state.value.stoppedIds.size == 1 }
        assertEquals("From Mac · why", model.transfers.state.value.rows[0].detail)
        // The question was about another transfer.
        model.transfers.discardStopped(setOf("other"))
        assertEquals(1, model.transfers.state.value.stoppedIds.size)
        model.transfers.discardStopped(model.transfers.state.value.stoppedIds)
        until("discarded") { model.transfers.state.value.rows.isEmpty() && model.message == "1 transfer discarded." }
        until("recent") { model.transfers.state.value.recent.size == 1 }
        val past = model.transfers.state.value.recent.single()
        assertEquals(listOf("From Mac", "Failed", "why", true, false), listOf(past.device, past.result, past.note, past.hasFailed, past.isSending))
        model.transfers.clearRecent()
        until("cleared") { model.transfers.state.value.recent.isEmpty() }
        model.transfers.accept(uuid(1))
        assertEquals("This offer is no longer available.", model.message)
    }

    @Test
    fun `Notifications ask only while the app is not visible`() = test {
        val model = pair()
        core.answer("answer_text", """{"text":"my secret"}""")
        listOffers(offer(1), offer(2, content = "clipboard"))
        core.emit("text-waiting", """{"messageId":"7","deviceName":"Mac","text":"my secret"}""")
        until("incoming") { model.transfers.state.value.incomingCount == 3 }
        assertTrue(model.notifications.alerts.value.isEmpty())

        model.setVisible(false)
        until("alerts") { model.notifications.alerts.value.size == 3 }
        val (file, clipboard, text) = model.notifications.alerts.value
        assertEquals("Mac wants to send a.txt." to listOf(AlertAction.Accept, AlertAction.AcceptAll, AlertAction.Decline), file.text to file.actions)
        assertEquals("Mac wants to send clipboard content." to listOf(AlertAction.Accept, AlertAction.Decline), clipboard.text to clipboard.actions)
        assertFalse("secret" in text.toString())
        until("service") { model.notifications.service.value?.title == "A device wants to send something" }

        model.notifications.perform(clipboard.id, AlertAction.Decline)
        model.notifications.perform(text.id, AlertAction.Accept)
        until("answers") { core.callsTo("reject_transfer").size == 1 && core.callsTo("answer_text").size == 1 }
        until("one alert") { model.notifications.alerts.value.filter { !it.isNews }.map { it.id } == listOf(file.id) }
        model.setVisible(true)
        until("no alerts") { model.notifications.alerts.value.isEmpty() }
    }

    @Test
    fun `Complete file is saved and can no longer be cancelled`() = test {
        core.answer("receive_file") {
            java.io.File(it.getValue("destination").toString().trim('"')).writeText("abc")
            json("""{"confirmation":"confirmed"}""")
        }
        val stored = java.util.concurrent.CountDownLatch(1)
        files.beforePublish = { stored.await(5, java.util.concurrent.TimeUnit.SECONDS) }
        val model = connect()
        listOffers(offer(1))
        until("offer") { model.transfers.state.value.offers.size == 1 }
        model.transfers.accept(uuid(1))
        until("saving") { model.transfers.state.value.rows.singleOrNull()?.phase == TransferPhase.Saving }
        assertEquals("From Mac · Saving", model.transfers.state.value.rows[0].detail)
        stored.countDown()
        until("saved") { model.transfers.state.value.rows.isEmpty() }
        until("received") { model.transfers.state.value.recent.singleOrNull()?.result == "Received" }
    }

    @Test
    fun `News waits in a notification until the user returns`() = test {
        core.answer("receive_file") {
            java.io.File(it.getValue("destination").toString().trim('"')).writeText("abc")
            json("""{"confirmation":"confirmed"}""")
        }
        val model = connect()
        listOffers(offer(1))
        until("offer") { model.transfers.state.value.offers.size == 1 }
        model.setVisible(false)
        until("alert") { model.notifications.alerts.value.size == 1 }
        model.notifications.perform(model.notifications.alerts.value[0].id, AlertAction.Accept)
        until("news") { model.notifications.alerts.value.singleOrNull()?.text == "a.txt saved in Downloads/SendCopy." }
        model.notifications.dismiss(model.notifications.alerts.value[0].id)
        until("dismissed") { model.notifications.alerts.value.isEmpty() }
    }

    @Test
    fun `Service notification follows the work`() = test {
        val sending = CompletableDeferred<JsonElement>()
        core.answer("send_file") { sending.await() }
        val model = pair()
        assertNull(model.notifications.service.value)
        model.send.begin(SharedContent(files = listOf(shared("a.txt"))))
        model.send.sendTo("mac")
        until("transfer") { model.transfers.state.value.rows.isNotEmpty() }
        model.setVisible(false)
        until("sending") { model.notifications.service.value == ServiceStatus("Sending a.txt", "To Mac · Waiting for the device", isTransferring = true) }
        sending.complete(json("null"))
        until("sent") { model.transfers.state.value.rows.isEmpty() }
        model.tick()
        until("no service") { model.notifications.service.value == null }

        model.settings.stayReachable(true)
        until("setting") { model.settings.state.value.staysReachable }
        model.tick()
        until("reachable") { model.notifications.service.value?.title == "Ready to receive" }
        model.notifications.reportRefusedService()
        until("warning") { model.notifications.alerts.value.singleOrNull()?.text.orEmpty().startsWith("Android stopped SendCopy") }
        model.setVisible(true)
        until("no warning") { model.notifications.alerts.value.isEmpty() }
        model.notifications.reportRefusedService()
        model.setVisible(false)
        delay(20)
        assertTrue(model.notifications.alerts.value.isEmpty())
        core.emit("core-offline")
        until("offline") { model.notifications.service.value?.title == "SendCopy is offline" }
    }

    @Test
    fun `Values have short texts`() {
        assertEquals(listOf("1 byte", "1023 bytes", "1 KB", "1.5 MB", "1 GB"), listOf(1L, 1023L, 1024L, 1536L * 1024, 1L shl 30).map(Texts::size))
        assertEquals(listOf("now", "59 min", "23 hr", "1 day", "2 days"), listOf(59L, 3599L, 86_399L, 172_799L, 172_800L).map { Texts.age(Duration.ofSeconds(it)) })
        assertEquals(listOf("No time limit", "1 day", "30 days"), listOf(0, 1, 30).map(Texts::keepDays))
        assertEquals(listOf("macOS", "Device", "BeOS"), listOf("macos", "", "BeOS").map(Texts::platform))
    }

    @Test
    fun `Damaged image from another device is not decoded`() = test {
        core.answer("receive_file", """{"confirmation":"confirmed"}""")
        val image = folder["image"].apply { writeBytes(ByteArray(24)) }
        core.answer("unpack_clipboard_bundle", """[{"format":"png","path":"${image.path}"}]""")
        val model = connect()
        listOffers(offer(1, content = "clipboard"))
        until("offer") { model.transfers.state.value.offers.size == 1 }
        model.transfers.accept(uuid(1))
        until("item") { model.titles == listOf("Clipboard image") }
        model.history.open(model.id("Clipboard image"))
        until("preview") { model.history.detail.value?.preview == Preview.Nothing("This image cannot be shown.") }
    }

    @Test
    fun `Relay traffic and a file that waits for the network are explained`() = test {
        val sending = CompletableDeferred<JsonElement>()
        core.answer("send_file") { sending.await() }
        core.answer("relay_usage", """{"groupBytes":1288490189,"groupLimit":5368709120,"resetsAt":1800144000000}""")
        val model = pair()
        model.settings.refreshTraffic()
        until("traffic") { model.settings.traffic.value != null }
        val traffic = model.settings.traffic.value!!
        assertEquals("1.2 GB of 5 GB", traffic.group.replace(',', '.'))
        assertTrue(traffic.help.startsWith("Resets on January 17."))
        model.send.begin(SharedContent(files = listOf(shared("a.txt"))))
        model.send.sendTo("mac")
        until("transfer") { core.callsTo("send_file").isNotEmpty() }
        val id = (core.callsTo("send_file").single()["transferId"] as JsonPrimitive).content
        core.running = mapOf(id to RunProgress(0.4, "Both devices must be on the same network."))
        model.tick()
        until("reason") { model.transfers.state.value.rows.single().let { it.detail == "To Mac · Both devices must be on the same network." && it.percent == null } }
        core.running = mapOf(id to RunProgress(0.4))
        model.tick()
        until("percent") { model.transfers.state.value.rows.single().let { it.detail == "To Mac · 40%" && it.percent == 40 } }
        sending.complete(json("null"))
        until("sent") { model.transfers.state.value.rows.isEmpty() }
    }

    @Test
    fun `Verification codes are off until the user knows what is read`() = test {
        val model = pair()
        assertEquals("Off", model.autoSend.state.value.summary)
        model.autoSend.turn(true)
        assertTrue(model.autoSend.asks.value)
        model.autoSend.agree(false)
        delay(20)
        assertFalse(model.autoSend.asks.value || model.autoSend.state.value.isOn)
        model.autoSend.turn(true)
        model.autoSend.agree(true)
        until("on") { model.autoSend.state.value.isOn }
        // The computers of the group, also when they are offline.
        assertEquals(listOf(ComputerRow("mac", "Mac", "macOS", false), ComputerRow("pc", "PC", "Windows · offline", false)), model.autoSend.state.value.computers)
        assertEquals("Not ready" to false, model.autoSend.state.value.let { it.summary to it.canTest })
        model.autoSend.choose("mac", true)
        until("chosen") { model.autoSend.state.value.canTest }
        access.value = CodeAccess(canRead = true, needsPairing = true)
        delay(20)
        assertEquals("Not ready", model.autoSend.state.value.summary)
        access.value = CodeAccess(canRead = true, needsPairing = true, isPaired = true)
        until("ready") { model.autoSend.state.value.summary == "On" }
        model.autoSend.turn(false)
        until("off") { model.autoSend.state.value.summary == "Off" }
    }

    @Test
    fun `Lost code is told when Android refused the service`() = test {
        fun notice(key: String) = PhoneNotice(key, "sms") { NoticeContent("Bank", "482913") }
        core.answer("find_code", """{"code":"482913"}""")
        core.fail("send_code", "rejected", "offline")
        val model = pair()
        model.autoSend.choose("mac", true)
        model.autoSend.agree(true)
        until("on") { model.autoSend.state.value.let { it.isOn && it.canTest } }
        model.setVisible(false)
        for (isRefused in listOf(false, true)) {
            val sending = launch { model.sendCode(notice("$isRefused"), setOf("sms"), "Messages") }
            until("service") { model.notifications.service.value?.title == "Sending a verification code" }
            if (isRefused) model.notifications.reportRefusedService()
            // A message without a code says nothing about the one that waits.
            core.answer("find_code", """{"code":null}""")
            model.sendCode(notice("other"), setOf("sms"), "Messages")
            core.answer("find_code", """{"code":"482913"}""")
            clock.now += Duration.ofMinutes(1)
            until("end") { model.tick(); sending.isCompleted && model.notifications.service.value == null }
            // A computer that is switched off is no problem of the phone.
            until("news $isRefused") { model.notifications.alerts.value.any { "battery settings" in it.text } == isRefused }
        }
    }

    @Test
    fun `Test code says what is missing`() = test {
        val states = ArrayDeque(listOf("received", "unconfirmed"))
        core.answer("send_code") {
            if (it["deviceId"] == json("\"pc\"")) throw FakeCore.failure("rejected", "offline") else json("""{"state":"${states.removeFirst()}"}""")
        }
        val model = pair()
        model.autoSend.choose("mac", true)
        model.autoSend.choose("pc", true)
        until("chosen") { model.autoSend.state.value.let { it.canTest && it.computers.all(ComputerRow::isChosen) } }
        model.autoSend.test()
        until("answers") { model.autoSend.answers.value == listOf("The code is on Mac.", "PC is offline. Open SendCopy there.") && model.activity.current.value == null }
        model.autoSend.test()
        until("no answer") { model.autoSend.answers.value.firstOrNull() == "No answer. In SendCopy on Mac, open Devices and turn on “Verification codes” for this phone." }
    }

    @Test
    fun `Setting explains why there is no computer`() = test {
        val model = open()
        assertEquals("Your computers appear when SendCopy is connected.", model.autoSend.state.value.hint)
        model.devices.connect()
        until("no group") { model.autoSend.state.value.hint == "Connect your computer with this phone in Devices first." }
        core.changeDevices(listOf(device("tab", "Tablet", "android")))
        until("no computer") { model.autoSend.state.value.hint == "Your group has no Mac and no Windows PC." }
    }

    private class FakeUpdater : Updater {
        override val version = AppVersion.read("1.0.0")!!
        var published: String? = "1.0.0"
        var checks = 0
        var installed = mutableListOf<String>()
        var answer = CompletableDeferred<Unit>()
        override suspend fun newest(): AppRelease? {
            checks++
            return AppRelease(AppVersion.read(published ?: throw SessionException("No internet."))!!, "https://example.com/a.apk", 2 shl 20, "")
        }
        override suspend fun install(release: AppRelease, progress: (Float) -> Unit) {
            installed += release.version.toString()
            progress(0.4f)
            answer.await()
            progress(1f)
            CompletableDeferred<Unit>().await()
        }
    }

    @Test
    fun `A new version is found once a day and problems stay quiet`() = test {
        val updater = FakeUpdater()
        val model = open(updater)
        val updates = model.updates
        suspend fun pass(time: Duration, checks: Int) {
            clock.now += time
            model.tick()
            repeat(20) { yield() }
            assertEquals(checks, updater.checks)
        }
        pass(Duration.ofSeconds(5), 0)
        pass(Duration.ofSeconds(5), 1)
        assertEquals(UpdatesUi(true, null, "", UpdateStatus.Idle), updates.state.value)
        updater.published = null
        pass(Duration.ofHours(23), 1)
        pass(Duration.ofHours(1), 2)
        assertEquals(UpdateStatus.Idle, updates.state.value?.status)
        updater.published = "1.10.0"
        pass(Duration.ofMinutes(59), 2)
        pass(Duration.ofMinutes(1), 3)
        until("update") { updates.state.value?.available == "1.10.0" }
        assertEquals("2 MB", updates.state.value?.size)
        updates.checkAutomatically(false)
        until("setting") { updates.state.value?.isAutomatic == false }
        pass(Duration.ofDays(3), 3)
    }

    @Test
    fun `The user checks and installs a new version`() = test {
        val updater = FakeUpdater()
        val updates = open(updater).updates
        updates.check()
        until("current") { updates.state.value?.status == UpdateStatus.Current }
        updater.published = null
        updates.check()
        until("problem") { updates.state.value?.status == UpdateStatus.Failed("No internet.") }
        updates.install()
        assertEquals(emptyList(), updater.installed)
        updater.published = "1.0.1"
        updates.check()
        until("update") { updates.state.value == UpdatesUi(true, "1.0.1", "2 MB", UpdateStatus.Idle) }
        updates.install()
        updates.install()
        until("download") { updates.state.value?.status == UpdateStatus.Downloading(40) }
        updates.cancel()
        until("cancelled") { updates.state.value?.status == UpdateStatus.Idle }
        updates.install()
        updater.answer.complete(Unit)
        until("question") { updates.state.value?.status == UpdateStatus.Installing }
        // The user left the question of Android and comes back.
        updates.install()
        until("next question") { updater.installed.size == 3 && updates.state.value?.status == UpdateStatus.Installing }
    }

    @Test
    fun `A copy from Google Play has no updates`() = test {
        val model = open()
        model.updates.check()
        model.updates.install()
        model.tick()
        assertNull(model.updates.state.value)
    }
}
