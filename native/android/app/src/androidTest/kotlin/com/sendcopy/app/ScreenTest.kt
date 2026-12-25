package com.sendcopy.app

import android.Manifest
import android.content.res.Configuration
import android.graphics.Bitmap
import android.os.ParcelFileDescriptor
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.isFocused
import androidx.compose.ui.test.junit4.v2.createEmptyComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.text.TextLayoutResult
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import com.sendcopy.domain.AppVersion
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.StoredFile
import com.sendcopy.domain.TransferJob
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.Clipboard
import com.sendcopy.presentation.GroupUi
import com.sendcopy.presentation.Section
import com.sendcopy.presentation.UpdateStatus
import com.sendcopy.presentation.Updater
import com.sendcopy.session.AppRelease
import com.sendcopy.session.Appearance
import com.sendcopy.session.FakeCore
import com.sendcopy.session.MemorySecrets
import com.sendcopy.session.RelaySession
import com.sendcopy.session.SessionOptions
import com.sendcopy.session.TempFolder
import com.sendcopy.session.TestClock
import com.sendcopy.session.TestFiles
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import org.junit.Rule

/** The real screens with the real model. Only the core and the phone are fake. */
class ScreenTest {
    @get:Rule
    val rule = createEmptyComposeRule()

    private class FakePhone : Phone {
        val calls = mutableListOf<String>()
        override val hasNotifications = MutableStateFlow(false)
        override fun pickFiles(peerId: String?) { calls += "pick $peerId" }
        override fun open(file: StoredFile) { calls += "open ${file.name}" }
        override fun askForNotificationsOnce() { calls += "ask" }
        override fun openNotificationSettings() { calls += "notifications" }
        override fun openAppSettings() { calls += "battery" }
        override fun openPrivacyPolicy() { calls += "privacy" }
    }

    private class FakeClipboard : Clipboard {
        var written: ClipEntry? = null
        var shared: SharedContent? = null
        override val confirmsCopies = false
        override suspend fun write(entry: ClipEntry) { written = entry }
        override suspend fun read() = shared
        override suspend fun readNew() = shared
        override fun skipNew() = Unit
    }

    private val folder = TempFolder()
    private val core = FakeCore()
    private val clock = TestClock()
    private val phone = FakePhone()
    private val clipboard = FakeClipboard()
    private lateinit var session: RelaySession
    private lateinit var model: AppModel
    private var scenario: ActivityScenario<ComponentActivity>? = null

    @AfterTest
    fun clean() {
        scenario?.close()
        if (display.width > 0) setDisplay(null)
        folder.close()
    }

    private fun show(content: @Composable () -> Unit) {
        scenario = ActivityScenario.launch(ComponentActivity::class.java).onActivity { activity ->
            activity.enableEdgeToEdge()
            activity.setContent {
                // Android 10 lets nobody but the user turn on the dark mode.
                val night = if (display.isDark) Configuration.UI_MODE_NIGHT_YES else Configuration.UI_MODE_NIGHT_NO
                val configuration = Configuration(LocalConfiguration.current).apply { uiMode = uiMode and Configuration.UI_MODE_NIGHT_MASK.inv() or night }
                CompositionLocalProvider(LocalConfiguration provides configuration) { SendCopyTheme(content = content) }
            }
         }
    }

    private fun act(action: suspend () -> Unit) {
        var isDone = false
        CoroutineScope(Dispatchers.Main).launch { action(); isDone = true }
        until("action") { isDone }
    }

    private fun until(what: String, condition: () -> Boolean) {
        try {
            rule.waitUntil(30_000) { condition() }
        } catch (error: Throwable) {
            throw AssertionError("Did not happen: $what. ${if (::model.isInitialized) model.activity.message.value else ""}", error)
        }
    }

    private fun open(skipsWelcome: Boolean = true, updater: Updater? = null) {
        act {
            session = RelaySession.open(SessionOptions(folder["data"], "Phone"), MemorySecrets(), TestFiles(folder["Download"]), CoroutineScope(Dispatchers.Main), core, clock, Dispatchers.Unconfined) { ByteArray(32) }
            model = AppModel(session, clipboard, CoroutineScope(Dispatchers.Main), clock, updater)
            model.setVisible(true)
        }
        show { AppScreen(model, phone) }
        rule.waitForIdle()
        if (skipsWelcome) tap("skipWelcome")
    }

    private fun connect() {
        act { model.devices.useOwnRelay(true); model.devices.typeServer("https://relay.example"); model.devices.connect() }
        until("connection") { model.devices.connection.value.isOnline && model.activity.current.value == null }
    }

    private fun join() {
        act { model.devices.typeWord(0, "river stone cloud lamp"); model.devices.joinGroup() }
        act { core.emit("devices-updated", """{"devices":[${device("mac", "MacBook Pro of a person with a long name", "macos", true)},${device("pc", "PC", "windows", false)}]}""") }
        until("devices") { (model.devices.group.value as? GroupUi.Member)?.peers?.size == 2 && model.activity.current.value == null }
    }

    private fun device(id: String, name: String, platform: String, isOnline: Boolean) = """{"deviceId":"$id","deviceName":"$name","platform":"$platform","isConnected":$isOnline}"""
    private fun offer(id: Int, name: String) =
        """{"transferId":"00000000-0000-0000-0000-00000000000$id","fileName":"$name","fileSize":1536,"senderDeviceId":"mac","senderDeviceName":"MacBook Pro of a person with a long name","route":"paired"}"""

    private fun fillHistory() = act {
        val png = ByteArrayOutputStream().also { Bitmap.createBitmap(400, 200, Bitmap.Config.ARGB_8888).apply { eraseColor(0xFF3377AA.toInt()) }.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        for (entry in listOf(
            ClipEntry.files(listOf(StoredFile("test:/a", "A very long file name of a yearly report that nobody can read in one line 2026.pdf")), "Mac", clock.now),
            ClipEntry.content(listOf(ClipPart(ClipFormat.Png, png)), "Mac", clock.now),
            ClipEntry.content(listOf(ClipPart.text("Formatted"), ClipPart(ClipFormat.Html, "<b>Formatted</b>".encodeToByteArray())), "PC", clock.now),
            ClipEntry.content(listOf(ClipPart.text("https://example.com/a/very/long/address/without/any/space/that/does/not/fit/into/one/line?and=more")), "Phone", clock.now),
            ClipEntry.content(listOf(ClipPart.text("Short")), "Phone", clock.now),
        )) session.history.add(entry)
        session.history.pin(session.history.current.value.entries.last().id)
    }

    private fun requestJoin() {
        core.answer("join_requests", """[{"deviceId":"tab","deviceName":"The tablet of a person with a long name","platform":"android"}]""")
        act { core.emit("join-requests-changed") }
        until("request") { model.devices.requests.value.size == 1 }
    }

    /** A saved device that takes files, one that needs a code, and one that is not saved yet. */
    private fun fillKnown() {
        fun known(id: String, name: String, more: String) = """{"knownDeviceId":"$id","knownDeviceName":"$name","knownDevicePlatform":"windows","isConnected":true,"action":"ask",$more}"""
        core.answer("known_devices", """[${known("office", "Office computer with a long name", """"remoteAction":"ask"""")},${known("old", "Old PC", """"remoteAction":"oneTimeCode","tag":"Family"""")}]""")
        core.answer("contacts", """[{"deviceId":"new","deviceName":"The laptop of a new friend","platform":"linux","fingerprint":"f","metAt":"1"}]""")
        act { core.emit("known-devices-changed") }
        until("known devices") { model.known.state.value.run { rows.size == 2 && suggestions.size == 1 } }
    }

    private fun openKnown() {
        act { model.known.open("office") }
        until("dialog") { rule.onAllNodesWithTag("knownSettings").fetchSemanticsNodes().isNotEmpty() }
    }

    /** Two offers, a text offer, two stopped transfers and our own code. */
    private fun fillTransfers() {
        core.fail("receive_resumable_file", "io")
        core.answer("create_one_time_file", """{"code":"123456","validitySeconds":60}""")
        core.answer("pending_offers", "[${offer(1, "first.pdf")},${offer(2, "second.pdf")},${offer(3, "A very long file name of a yearly report that nobody can read in one line 2026.pdf")},${offer(4, TransferJob.BUNDLE_NAME)}]")
        act { core.emit("transfer-v2-offers") }
        act { core.emit("clipboard-incoming", """{"clipboardTransferId":"7","text":"Meet me at the station at ten.","from":{"deviceName":"Mac"}}""") }
        until("offers") { model.transfers.state.value.incomingCount == 5 }
        act { for (offer in model.transfers.state.value.offers.take(2)) model.transfers.accept(offer.id) }
        until("stopped transfers") { model.transfers.state.value.stoppedCount == 2 }
        act { session.codes.share(ClipEntry.content(listOf(ClipPart.text("Shared by code")), "Phone", clock.now).outgoing()) }
        until("code") { model.transfers.share.value != null }
    }

    private fun tap(tag: String) {
        val node = rule.onAllNodesWithTag(tag).onFirst()
        if (scrollParent(node.fetchSemanticsNode()) != null) node.performScrollTo()
        node.performClick()
        rule.waitForIdle()
    }

    private fun go(section: Section) = tap("section.$section")

    // Behaviour

    @Test
    fun firstStartConnectsToARelayAndPairs() {
        open(skipsWelcome = false)
        rule.onNodeWithTag("server").assertDoesNotExist()
        tap("changeRelay")
        rule.onNodeWithTag("server").performTextInput("https://relay.example")
        tap("connect")
        until("connection") { model.devices.connection.value.isOnline }
        go(Section.Devices)
        rule.onNodeWithTag("join").assertIsNotEnabled()
        InstrumentationRegistry.getInstrumentation().run { uiAutomation.grantRuntimePermission(targetContext.packageName, Manifest.permission.CAMERA) }
        tap("scanQr")
        until("camera") { rule.onAllNodesWithTag("scanner").fetchSemanticsNodes().isNotEmpty() }
        tap("closeScanner")
        rule.onNodeWithTag("scanner").assertDoesNotExist()
        rule.onNodeWithTag("pairingInput.1").performScrollTo().performTextInput("one ")
        rule.onNodeWithTag("pairingInput.1").assertTextEquals("one")
        until("next box") { rule.onAllNodes(hasTestTag("pairingInput.2") and isFocused()).fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithTag("pairingInput.2").performScrollTo().performTextInput("two three four")
        rule.onNodeWithTag("join").assertIsEnabled()
        tap("join")
        until("group") { model.devices.group.value is GroupUi.Member }
        until("question about notifications") { "ask" in phone.calls }
        assertEquals("one-two-three-four", (model.devices.group.value as GroupUi.Member).pairingCode)
        rule.onNodeWithTag("pairingCode").assertDoesNotExist()
        tap("showQr")
        until("picture") { rule.onAllNodesWithTag("qrCode").fetchSemanticsNodes().isNotEmpty() }
        rule.onNodeWithTag("pairingCode").assertTextEquals("one-two-three-four")
        tap("copyCode")
        rule.onNodeWithTag("copyCode").assertTextEquals("Copied")
        tap("closeQr")
        rule.onNodeWithTag("qrCode").assertDoesNotExist()
    }

    @Test
    fun deviceOfAnotherGroupWaitsForAMember() {
        core.fail("pair", "rejected", "approval_required")
        open()
        connect()
        go(Section.Devices)
        rule.onNodeWithTag("pairingInput.1").performScrollTo().performTextInput("river stone cloud lamp")
        tap("join")
        until("waiting") { rule.onAllNodesWithTag("cancelJoin").fetchSemanticsNodes().isNotEmpty() }
        core.answer("pair")
        core.answer("join_state", """{"state":"approved"}""")
        act { core.emit("join-answered") }
        until("group") { model.devices.group.value is GroupUi.Member }
    }

    @Test
    fun joinRequestIsAnswered() {
        open()
        connect()
        join()
        requestJoin()
        go(Section.History)
        tap("showRequests")
        core.answer("join_requests", "[]")
        tap("acceptJoin")
        until("answer") { core.callsTo("answer_join").size == 1 && model.devices.requests.value.isEmpty() }
    }

    @Test
    fun knownDeviceIsSavedAndChanged() {
        open()
        connect()
        fillKnown()
        go(Section.Devices)
        tap("saveContact")
        until("saved") { core.callsTo("add_known_device").size == 1 && model.activity.current.value == null }
        openKnown()
        tap("rule.Allow")
        until("rule") { core.callsTo("update_known_device").size == 1 && model.activity.current.value == null }
        rule.onNodeWithTag("tagInput").performScrollTo().performTextInput("Studio")
        tap("saveTag")
        until("tag") { core.callsTo("update_known_device").size == 2 && model.activity.current.value == null }
        tap("deleteKnown")
        tap("confirm")
        until("deleted") { core.callsTo("delete_known_device").size == 1 }
    }

    @Test
    fun aNewVersionIsShownAndInstalled() {
        val installed = CompletableDeferred<AppRelease>()
        open(updater = object : Updater {
            override val version = AppVersion.read("1.0.0")!!
            override suspend fun newest() = AppRelease(AppVersion.read("1.2.0")!!, "https://example.com/a.apk", 1 shl 20, "")
            override suspend fun install(release: AppRelease, progress: (Float) -> Unit) {
                progress(0.5f)
                installed.complete(release)
                CompletableDeferred<Unit>().await()
            }
        })
        rule.onNodeWithTag("updateBadge", useUnmergedTree = true).assertDoesNotExist()
        go(Section.Settings)
        tap("checkNow")
        until("new version") { model.updates.state.value?.available == "1.2.0" }
        tap("installUpdate")
        until("download") { model.updates.state.value?.status == UpdateStatus.Downloading(50) && installed.isCompleted }
        tap("cancelUpdate")
        until("cancelled") { model.updates.state.value?.status == UpdateStatus.Idle }
        tap("checkUpdates")
        until("setting") { model.updates.state.value?.isAutomatic == false }
        tap("closeSettings")
        rule.waitUntil(30_000) { rule.onAllNodesWithTag("updateBadge", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty() }
    }

    @Test
    fun appearanceAndNameAreChanged() {
        open()
        go(Section.Settings)
        tap("appearance")
        tap("appearance.Dark")
        until("dark") { model.settings.state.value.appearance == Appearance.Dark }
        rule.onNodeWithTag("deviceName").performScrollTo().performTextReplacement("Pocket")
        tap("rename")
        until("name") { session.deviceName == "Pocket" }
        tap("privacy")
        until("privacy policy") { "privacy" in phone.calls }
        tap("shareCopies")
        tap("copyReceived")
        until("clipboard") { model.settings.state.value.run { sharesCopies && !copiesReceived } }
    }

    @Test
    fun historyCopiesOpensPinsAndDeletes() {
        open()
        go(Section.History)
        clipboard.shared = SharedContent("from another app")
        tap("addFromClipboard")
        until("item") { model.history.state.value.rows.size == 1 }
        tap("copyItem")
        until("copy") { clipboard.written?.title == "from another app" }
        tap("item")
        tap("detail.menu")
        tap("pin")
        until("pin") { model.history.state.value.rows[0].isPinned }
        tap("detail.menu")
        tap("delete")
        until("list") { rule.onAllNodesWithTag("detail").fetchSemanticsNodes().isEmpty() && model.history.state.value.rows.isEmpty() }
    }

    @Test
    fun aLongPressDeletesAnItemWithoutOpeningIt() {
        open()
        go(Section.History)
        clipboard.shared = SharedContent("from another app")
        tap("addFromClipboard")
        until("item") { model.history.state.value.rows.size == 1 }
        rule.onNodeWithTag("item").performTouchInput { longClick() }
        until("menu") { rule.onAllNodesWithTag("deleteItem").fetchSemanticsNodes().isNotEmpty() }
        assertTrue(rule.onAllNodesWithTag("detail").fetchSemanticsNodes().isEmpty())
        tap("deleteItem")
        until("list") { model.history.state.value.rows.isEmpty() }
    }

    @Test
    fun clearingAsksFirstAndSearchHasAButtonToEndIt() {
        open()
        fillHistory()
        go(Section.History)
        rule.onNodeWithTag("search").performTextInput("zzz")
        until("no match") { model.history.state.value.rows.isEmpty() }
        tap("search.clear")
        until("all") { model.history.state.value.rows.size == 5 }
        tap("history.menu")
        tap("clearHistory")
        tap("dismiss")
        assertEquals(5, model.history.state.value.rows.size)
        tap("history.menu")
        tap("clearHistory")
        tap("confirm")
        until("only the pinned item") { model.history.state.value.rows.size == 1 }
    }

    @Test
    fun sharedContentGoesToTheChosenDevice() {
        open()
        connect()
        join()
        val file = folder["a.txt"].apply { writeText("abc") }
        act { model.send.begin(SharedContent(files = listOf(SharedFile("test:${file.path}", "a.txt", null, 3)))) }
        until("question") { rule.onAllNodesWithTag("sendTo").fetchSemanticsNodes().size == 2 }
        tap("sendTo")
        until("sent") { core.callsTo("send_resumable_file").size == 1 }
        until("closed") { rule.onAllNodesWithTag("sendSheet").fetchSemanticsNodes().isEmpty() }
    }

    @Test
    fun bannerLeadsToTheOffersAndStoppedTransfersCanBeDiscarded() {
        open()
        connect()
        join()
        fillTransfers()
        go(Section.History)
        tap("showIncoming")
        tap("discardAll")
        tap("confirm")
        until("discarded") { model.transfers.state.value.rows.isEmpty() && model.transfers.state.value.recent.isNotEmpty() }
        tap("declineText")
        until("answer") { model.transfers.state.value.textOffer == null }
        tap("decline")
        until("declined") { core.callsTo("reject_resumable").size == 1 }
        tap("pickFiles")
        assertTrue("pick null" in phone.calls)
    }

    // Layout

    private class Display(val width: Int, val height: Int, val density: Int, val fontScale: Float = 1f, val isDark: Boolean = false)

    private var display = Display(0, 0, 0)

    /** Changes the emulator itself, so that dialogs follow too. Null returns to its own display. */
    private fun setDisplay(display: Display?) {
        this.display = display ?: Display(0, 0, 0)
        fun pixels(length: Int) = length * display!!.density / 160
        shell(if (display == null) "wm size reset" else "wm size ${pixels(display.width)}x${pixels(display.height)}")
        shell(if (display == null) "wm density reset" else "wm density ${display.density}")
        shell("settings put system font_scale ${display?.fontScale ?: 1f}")
        if (display == null) return
        val size = "${pixels(display.width)}x${pixels(display.height)}"
        // Android limits the size to twice that of the real screen, and says nothing.
        assertTrue(size in shell("wm size"), "This emulator is too small for a display of $size. Use one with at least 822x1782 pixels.")
        val resources = InstrumentationRegistry.getInstrumentation().targetContext.resources
        until("display") { resources.configuration.let { it.densityDpi == display.density && it.fontScale == display.fontScale } }
    }

    /** The command is over when its output ends. */
    private fun shell(command: String): String =
        ParcelFileDescriptor.AutoCloseInputStream(InstrumentationRegistry.getInstrumentation().uiAutomation.executeShellCommand(command)).use { it.readBytes() }.decodeToString()

    @Test fun smallPhone() = everyPage("small", Display(320, 568, 160))
    @Test fun smallPhoneWithTheLargestText() = everyPage("small-text2", Display(320, 568, 160, fontScale = 2f))
    @Test fun smallPhoneWithLargeText() = everyPage("small-text15", Display(320, 568, 160, fontScale = 1.5f))
    @Test fun usualPhone() = everyPage("phone", Display(411, 891, 320))
    @Test fun usualPhoneInTheDarkWithLargeText() = everyPage("phone-dark", Display(411, 891, 320, fontScale = 1.5f, isDark = true))
    @Test fun phoneThatIsTurned() = everyPage("turned", Display(740, 360, 160))
    @Test fun tablet() = everyPage("tablet", Display(1280, 800, 160))

    /** Opens each page in its fullest state, and checks that nothing is cut off. */
    private fun everyPage(name: String, display: Display) {
        setDisplay(display)
        val problems = mutableListOf<String>()
        fun check(page: String) {
            rule.waitForIdle()
            capture("$name-$page")
            problems += checkLayout().map { "$page: $it" }
        }
        open(skipsWelcome = false)
        check("welcome")
        tap("changeRelay"); check("welcome-own")
        tap("skipWelcome")
        check("history-empty")
        go(Section.Settings); check("settings-offline")
        go(Section.Devices); check("devices-offline")
        go(Section.History)
        fillHistory()
        until("items") { rule.onAllNodesWithTag("item").fetchSemanticsNodes().isNotEmpty() }
        // The rows glide to their places, and the picture is decoded.
        Thread.sleep(1_000)
        check("history")
        for ((page, title) in listOf("file" to "A very long", "image" to "Clipboard image", "rich" to "Formatted")) {
            act { model.history.open(model.history.state.value.rows.first { it.title.startsWith(title) }.id) }
            check("detail-$page")
            tap("back")
        }
        connect()
        go(Section.Devices); check("devices-no-group")
        core.fail("pair", "rejected", "approval_required")
        act { model.devices.typeWord(0, "river stone cloud lamp"); model.devices.joinGroup() }
        until("waiting") { model.devices.group.value is GroupUi.Waiting && model.activity.current.value == null }
        check("devices-waiting")
        core.answer("pair")
        tap("cancelJoin")
        until("no request") { model.devices.group.value == GroupUi.None && model.activity.current.value == null }
        join()
        check("devices")
        requestJoin()
        fillKnown()
        check("devices-known")
        openKnown(); check("known-settings")
        tap("closeKnown")
        tap("leaveGroup"); check("question")
        tap("dismiss")
        fillTransfers()
        check("banner")
        go(Section.Transfers); check("transfers")
        act { model.settings.stayReachable(true) }
        go(Section.Settings); check("settings")
        tap("appearance"); check("settings-appearance")
        tap("dismiss")
        tap("keep"); check("settings-keep")
        tap("keep.90")
        until("choice") { model.settings.state.value.keepDays == 90 }
        act { model.send.begin(ClipEntry.content(listOf(ClipPart.text("Something to send")), "Phone", clock.now)) }
        until("question") { rule.onAllNodesWithTag("sendSheet").fetchSemanticsNodes().isNotEmpty() }
        check("send")
        assertTrue(problems.isEmpty(), problems.distinct().joinToString("\n", "\n"))
    }

    @Test
    fun failedStartOffersAnotherAttempt() {
        setDisplay(Display(320, 568, 160, fontScale = 2f))
        var attempts = 0
        show { FailedScreen("The key of the saved data is missing. The data was not changed.") { attempts++ } }
        rule.waitForIdle()
        assertEquals(emptyList(), checkLayout())
        tap("retryStart")
        assertEquals(1, attempts)
    }

    private fun all(matcher: SemanticsMatcher) = rule.onAllNodes(matcher, useUnmergedTree = true)

    private fun checkLayout(): List<String> {
        val problems = mutableListOf<String>()
        val density = InstrumentationRegistry.getInstrumentation().targetContext.resources.displayMetrics.density
        val isText = SemanticsMatcher.keyIsDefined(SemanticsActions.GetTextLayoutResult)
        val isButton = SemanticsMatcher.keyIsDefined(SemanticsActions.OnClick)
        val buttons = mutableListOf<Pair<SemanticsNode, Rect>>()
        val matcher = isText or isButton
        for (id in all(matcher).fetchSemanticsNodes().map { it.id }) {
            val handle = all(SemanticsMatcher("ID $id") { it.id == id }).onFirst()
            // A message at the bottom goes away meanwhile.
            var node = all(matcher).fetchSemanticsNodes().find { it.id == id } ?: continue
            val viewport = scrollParent(node)
            if (viewport != null) {
                handle.performScrollTo()
                rule.waitForIdle()
                node = handle.fetchSemanticsNode()
            }
            val name = describe(node)
            val visible = node.boundsInRoot
            val fits = viewport == null || node.size.height <= viewport.boundsInRoot.height
            if (visible.width < node.size.width - 1 || (fits && visible.height < node.size.height - 1)) problems += "$name is cut off: $visible of ${node.size}"
            if (node.config.getOrNull(SemanticsActions.OnClick) != null && node.config.getOrNull(SemanticsProperties.IsEditable) != true) {
                val target = node.touchBoundsInRoot
                if (target.width < 48 * density - 1 || target.height < 48 * density - 1) problems += "$name is too small to touch: $target"
                // The dark area behind a sheet closes it.
                if (viewport == null && visible.height < node.root!!.semanticsOwner.rootSemanticsNode.size.height * 0.9f) buttons += node to visible
            }
            val layouts = mutableListOf<TextLayoutResult>()
            node.config.getOrNull(SemanticsActions.GetTextLayoutResult)?.action?.invoke(layouts)
            val layout = layouts.firstOrNull() ?: continue
            if (node.config.getOrNull(SemanticsProperties.TestTag) == "userText") continue
            // Half pixels are rounded.
            val width = (0 until layout.lineCount).maxOf { layout.getLineRight(it) - layout.getLineLeft(it) }
            if (width > layout.size.width + 1 || layout.multiParagraph.height > layout.size.height + 1 || layout.multiParagraph.didExceedMaxLines)
                problems += "$name does not fit into ${layout.size}"
            val text = layout.layoutInput.text.text
            for (line in 0 until layout.lineCount - 1) {
                val end = layout.getLineEnd(line)
                if (end in 1 until text.length && text[end - 1].isLetter() && text[end].isLetter()) problems += "$name is broken inside a word"
            }
        }
        for ((i, a) in buttons.withIndex()) for (b in buttons.drop(i + 1)) {
            val overlap = a.second.intersect(b.second)
            if (a.first.root === b.first.root && overlap.width > 1 && overlap.height > 1 && !isInside(a.first, b.first) && !isInside(b.first, a.first))
                problems += "${describe(a.first)} covers ${describe(b.first)}"
        }
        return problems
    }

    private fun isInside(node: SemanticsNode, parent: SemanticsNode) = generateSequence(node.parent) { it.parent }.any { it.id == parent.id }

    private fun scrollParent(node: SemanticsNode) = generateSequence(node.parent) { it.parent }.firstOrNull { it.config.getOrNull(SemanticsActions.ScrollBy) != null }

    private fun describe(node: SemanticsNode): String {
        val parts = generateSequence(node) { it.parent }.mapNotNull { it.config.getOrNull(SemanticsProperties.TestTag) }.take(2).toList()
        val text = node.config.getOrNull(SemanticsProperties.Text)?.joinToString { it.text }.orEmpty()
        return "${parts.reversed().joinToString("/")} \"${text.take(30)}\""
    }

    /** Pictures for people, with the argument `pictures`. The checks do not need them. */
    private fun capture(name: String) {
        if (InstrumentationRegistry.getArguments().getString("pictures") == null) return
        val target = InstrumentationRegistry.getInstrumentation().targetContext.getExternalFilesDir("pictures")
        val picture = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot()
        File(target, "$name.png").outputStream().use { picture.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }
}
