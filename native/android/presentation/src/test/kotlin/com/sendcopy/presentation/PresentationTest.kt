package com.sendcopy.presentation

import com.sendcopy.domain.AppVersion
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipKind
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.TransferJob
import com.sendcopy.session.AppRelease
import com.sendcopy.session.Appearance
import com.sendcopy.session.FakeCore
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
        return AppModel(session, clipboard, this, clock, updater).also {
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

    /** A phone in a group with a Mac that is online and a PC that is offline. */
    private suspend fun CoroutineScope.pair(): AppModel {
        val model = connect()
        model.devices.typeWord(0, "one two three four")
        model.devices.joinGroup()
        core.emit("devices-updated", """{"devices":[${device("mac", "Mac", "macos", true)},${device("pc", "PC", "windows", false)}]}""")
        until("devices") { (model.devices.group.value as? GroupUi.Member)?.peers?.size == 2 && model.activity.current.value == null }
        return model
    }

    private fun device(id: String, name: String, platform: String, isOnline: Boolean) =
        """{"deviceId":"$id","deviceName":"$name","platform":"$platform","isConnected":$isOnline}"""

    private fun uuid(id: Int) = "00000000-0000-0000-0000-00000000000$id"
    private fun offer(id: Int, name: String = "a.txt", route: String = "paired") =
        """{"transferId":"${uuid(id)}","fileName":"$name","fileSize":1536,"senderDeviceId":"mac","senderDeviceName":"Mac","route":"$route"}"""

    private fun listOffers(vararg offers: String) {
        core.answer("pending_offers", offers.joinToString(",", "[", "]"))
        core.emit("transfer-v2-offers")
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
        // Without its group the phone must not look connected.
        core.fail("reattach", "timeout")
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
        core.answer("generate_pairing_code", """{"pairingCode":"one two"}""")
        val model = connect()
        until("no group") { model.devices.group.value == GroupUi.None }
        model.devices.createGroup()
        until("group") { model.devices.group.value == GroupUi.Member("one two", emptyList()) }
        until("idle") { model.activity.current.value == null }
        model.devices.leaveGroup()
        until("left") { model.devices.group.value == GroupUi.None }
        core.emit("core-offline")
        until("unknown") { model.devices.group.value == GroupUi.Unknown }
    }

    @Test
    fun `Phone waits for a member and joins`() = test {
        core.fail("pair", "rejected", "approval_required")
        val model = connect()
        model.devices.typeWord(0, "one two three four")
        model.devices.joinGroup()
        until("waiting") { model.devices.group.value == GroupUi.Waiting("one-two-three-four") && model.activity.current.value == null }
        assertEquals("Accept this phone on any device of the group.", model.message)
        core.answer("pair")
        core.answer("join_state", """{"state":"approved"}""")
        core.emit("join-answered")
        until("group") { model.devices.group.value is GroupUi.Member }
    }

    @Test
    fun `Join request is answered in the app and in a notification`() = test {
        val model = pair()
        core.answer("join_requests", """[{"deviceId":"tab","deviceName":"Tablet","platform":"android"},{"deviceId":"pc2","deviceName":"PC 2","platform":"windows"}]""")
        core.emit("join-requests-changed")
        until("requests") { model.devices.requests.value.map { it.name to it.detail } == listOf("Tablet" to "Android", "PC 2" to "Windows") }
        core.answer("join_requests", """[{"deviceId":"pc2","deviceName":"PC 2","platform":"windows"}]""")
        model.devices.answer("tab", accept = true)
        until("accepted") { model.message == "Tablet can join now." }
        model.setVisible(false)
        until("alert") { model.notifications.alerts.value.size == 1 }
        val alert = model.notifications.alerts.value.single()
        assertEquals("PC 2 wants to join your group." to listOf(AlertAction.Accept, AlertAction.Decline), alert.text to alert.actions)
        core.answer("join_requests", "[]")
        model.notifications.perform(alert.id, AlertAction.Decline)
        until("answered") { model.notifications.alerts.value.none { it.id == alert.id } }
        assertEquals(listOf("true", "false"), core.callsTo("answer_join").map { it["accept"].toString() })
    }

    @Test
    fun `Known device is saved, tagged, synced and chosen`() = test {
        core.answer("contacts", """[{"deviceId":"pc2","deviceName":"Office","platform":"windows","fingerprint":"f","metAt":"1"},{"deviceId":"x","deviceName":"Other","platform":"linux","fingerprint":"g","metAt":"1"}]""")
        val model = pair()
        until("suggestions") { model.known.state.value.suggestions.map { it.name } == listOf("Office", "Other") }
        model.known.dismiss("x|1")
        until("dismissed") { model.known.state.value.suggestions.size == 1 }
        fun office(more: String) = """{"knownDeviceId":"pc2","knownDeviceName":"Office","knownDevicePlatform":"windows","isConnected":true,$more}"""
        // The Mac is in the group, so it is not in this list.
        val mac = """{"knownDeviceId":"mac","knownDeviceName":"Mac","knownDevicePlatform":"macos","action":"ask"}"""
        core.answer("known_devices", """[$mac,${office(""""action":"ask","remoteAction":"ask"""")}]""")
        core.answer("contacts", "[]")
        model.known.save("pc2|1")
        until("saved") { model.known.state.value.rows.size == 1 && model.activity.current.value == null }
        val row = model.known.state.value.rows.single()
        assertEquals("Windows · asks before it receives" to true, row.peer.detail to row.canReceive)

        model.known.open("pc2")
        until("settings") { model.known.opened.value == row }
        core.answer("known_devices", """[${office(""""action":"allow","remoteAction":"oneTimeCode","tag":"Studio"""")}]""")
        model.known.saveTag("Studio")
        until("tag") { model.known.opened.value?.tag == "Studio" && model.activity.current.value == null }
        assertEquals(listOf("Studio", "Family", "Work", "Friends"), model.known.state.value.tags)
        assertEquals(DeviceRule.Allow to "Windows · receives only with a one-time code", model.known.opened.value!!.let { it.rule to it.peer.detail })

        // A device that needs a code is no choice for sending.
        model.send.begin(SharedContent("look"))
        until("choice") { model.send.state.value?.peers?.map { it.name } == listOf("Mac", "PC") }
    }

    @Test
    fun `Known device can be chosen without a group`() = test {
        core.answer("known_devices", """[{"knownDeviceId":"pc2","knownDeviceName":"Office","knownDevicePlatform":"windows","isConnected":true,"action":"ask","remoteAction":"ask"}]""")
        val model = connect()
        until("list") { model.known.state.value.rows.size == 1 }
        model.send.begin(SharedContent(files = listOf(shared("a.txt"))))
        until("choice") { model.send.state.value?.peers?.map { it.id } == listOf("pc2") && model.send.state.value?.hint == null }
        model.send.sendTo("pc2")
        until("sent") { core.callsTo("send_resumable_file").size == 1 }
        assertEquals("\"known\"", core.callsTo("send_resumable_file").single()["route"].toString())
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

        core.emit("clipboard-update", """{"text":"from Mac","from":{"deviceName":"Mac"}}""")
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
        core.fail("pair", "rejected")
        assertFalse(model.devices.canJoin.value)
        model.devices.typeWord(0, "wrong code of nobody")
        until("button") { model.devices.canJoin.value }
        model.devices.joinGroup()
        until("message") { model.message == "why" && model.activity.current.value == null }
        assertEquals(listOf("wrong", "code", "of", "nobody"), model.devices.pairingInputs.map { it.value })
        core.answer("pair")
        model.devices.joinGroup()
        until("joined") { model.devices.group.value is GroupUi.Member && model.devices.pairingInputs.all { it.value.isEmpty() } }
    }

    @Test
    fun `Code is typed into four boxes or scanned`() = test {
        val model = connect()
        assertEquals(1, model.devices.typeWord(0, "River "))
        assertEquals(null, model.devices.typeWord(1, "stone"))
        delay(20)
        assertFalse(model.devices.canJoin.value)
        model.devices.joinGroup()
        model.devices.scanned("https://example.com")
        until("message") { model.message == "This is not a pairing code of SendCopy." }
        assertEquals(listOf("river", "stone", "", ""), model.devices.pairingInputs.map { it.value })
        assertTrue(core.callsTo("pair").isEmpty())
        model.devices.scanned("cloud-lamp-river-stone")
        until("joined") { model.devices.group.value is GroupUi.Member }
        assertEquals(json("\"cloud-lamp-river-stone\""), core.callsTo("pair").single()["pairingCode"])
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
        until("sent") { core.callsTo("send_resumable_file").size == 2 }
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
        assertTrue(core.callsTo("send_resumable_file").isEmpty())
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
        core.answer("create_one_time_file", """{"code":"123456","validitySeconds":60}""")
        val model = connect()
        model.add("hello")
        model.send.begin(model.history.entry(model.id("hello"))!!)
        until("question") { model.send.state.value?.canUseCode == true }
        model.send.sendByCode()
        until("code") { model.transfers.share.value == ShareUi("123 456", "hello", "Expires in 60 s") }
        clock.now += Duration.ofMillis(18_500)
        model.tick()
        until("countdown") { model.transfers.share.value?.countdown == "Expires in 42 s" }
        model.transfers.cancelShare()
        until("cancelled") { model.transfers.share.value == null }
    }

    @Test
    fun `Entered code needs six digits`() = test {
        core.answer("claim_one_time_transfer", """{"senderDeviceName":"Mac","text":"hello"}""")
        val model = connect()
        model.transfers.typeCode("123 45")
        delay(20)
        assertFalse(model.transfers.canClaim.value)
        model.transfers.typeCode("123 456")
        until("button") { model.transfers.canClaim.value }
        model.transfers.claim()
        until("text") { model.titles == listOf("hello") && model.message == "Received text from Mac. It is ready to paste." }
        until("empty field") { model.transfers.codeInput.value.isEmpty() }
    }

    @Test
    fun `Offer becomes a transfer that can be retried and discarded`() = test {
        val receiving = CompletableDeferred<JsonElement>()
        core.answer("receive_resumable_file") { receiving.await() }
        val model = connect()
        // The name is made to look like a PDF.
        listOffers(offer(1, "invoice\\u202Efdp.apk"), offer(2, TransferJob.BUNDLE_NAME), offer(3, route = "one-time"))
        until("offers") { model.transfers.state.value.incomingCount == 3 }
        val offers = model.transfers.state.value.offers
        assertEquals(listOf("invoicefdp.apk", "Incoming clipboard", "a.txt"), offers.map { it.title })
        assertEquals(listOf(true, false, false), offers.map { it.canReceiveAll })
        assertEquals("Mac · 1.5 KB", offers[0].detail)

        model.transfers.accept(uuid(1))
        until("running") { model.transfers.state.value.rows.singleOrNull()?.phase == TransferPhase.Running }
        assertEquals("From Mac · Starting" to 2, model.transfers.state.value.let { it.rows[0].detail to it.incomingCount })
        receiving.completeExceptionally(FakeCore.failure("io"))
        until("stopped") { model.transfers.state.value.stoppedCount == 1 }
        assertEquals("From Mac · why", model.transfers.state.value.rows[0].detail)
        model.transfers.discardStopped()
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
        val model = connect()
        model.devices.typeWord(0, "one two three four")
        model.devices.joinGroup()
        until("group") { model.devices.group.value is GroupUi.Member }
        listOffers(offer(1), offer(2, TransferJob.BUNDLE_NAME))
        core.emit("clipboard-incoming", """{"clipboardTransferId":"7","text":"my secret","from":{"deviceName":"Mac"}}""")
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
        until("answers") { core.callsTo("reject_resumable").size == 1 && core.callsTo("clipboard_accept").size == 1 }
        until("one alert") { model.notifications.alerts.value.map { it.id } == listOf(file.id) }
        model.setVisible(true)
        until("no alerts") { model.notifications.alerts.value.isEmpty() }
    }

    @Test
    fun `Complete file is saved and can no longer be cancelled`() = test {
        core.answer("receive_resumable_file") {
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
        core.answer("receive_resumable_file") {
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
        core.answer("send_resumable_file") { sending.await() }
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
        core.answer("receive_resumable_file", """{"confirmation":"confirmed"}""")
        val image = folder["image"].apply { writeBytes(ByteArray(24)) }
        core.answer("unpack_clipboard_bundle", """[{"format":"png","path":"${image.path}"}]""")
        val model = connect()
        listOffers(offer(1, TransferJob.BUNDLE_NAME))
        until("offer") { model.transfers.state.value.offers.size == 1 }
        model.transfers.accept(uuid(1))
        until("item") { model.titles == listOf("Clipboard image") }
        model.history.open(model.id("Clipboard image"))
        until("preview") { model.history.detail.value?.preview == Preview.Nothing("This image cannot be shown.") }
    }

    @Test
    fun `Relay traffic and a file that waits for the network are explained`() = test {
        val sending = CompletableDeferred<JsonElement>()
        core.answer("send_resumable_file") { sending.await() }
        core.answer("relay_usage", """{"groupBytes":1288490189,"groupLimit":5368709120,"resetsAt":1800144000000}""")
        val model = pair()
        model.settings.refreshTraffic()
        until("traffic") { model.settings.traffic.value != null }
        val traffic = model.settings.traffic.value!!
        assertEquals("1.2 GB of 5 GB", traffic.group.replace(',', '.'))
        assertTrue(traffic.help.startsWith("Resets on January 17."))
        model.send.begin(SharedContent(files = listOf(shared("a.txt"))))
        model.send.sendTo("mac")
        until("transfer") { core.callsTo("send_resumable_file").isNotEmpty() }
        val id = (core.callsTo("send_resumable_file").single()["transferId"] as JsonPrimitive).content
        core.running = mapOf(id to RunProgress(0.4, "Both devices must be on the same network."))
        model.tick()
        until("reason") { model.transfers.state.value.rows.single().let { it.detail == "To Mac · Both devices must be on the same network." && it.percent == null } }
        core.running = mapOf(id to RunProgress(0.4))
        model.tick()
        until("percent") { model.transfers.state.value.rows.single().let { it.detail == "To Mac · 40%" && it.percent == 40 } }
        sending.complete(json("null"))
        until("sent") { model.transfers.state.value.rows.isEmpty() }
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
