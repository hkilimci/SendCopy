package com.sendcopy.platform

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationManager
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.service.notification.StatusBarNotification
import androidx.test.platform.app.InstrumentationRegistry
import com.sendcopy.domain.ClipKind
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.StoredFile
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.GroupUi
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.PhoneFiles
import com.sendcopy.session.RelaySession
import com.sendcopy.session.SecretStore
import com.sendcopy.session.SessionOptions
import java.io.File
import java.io.FileInputStream
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.junit.Assume.assumeNotNull

/** The app without its screens: the Rust core, the Keystore, the service and the notifications, with a real relay on the computer. */
class HostTest {
    private val manager = context.getSystemService(NotificationManager::class.java)
    private fun notification(id: Int): StatusBarNotification? = manager.activeNotifications.find { it.id == id }
    private val service get() = notification(PhoneNotifications.SERVICE)
    private val alert get() = notification(1)
    private fun title(shown: StatusBarNotification?) = shown?.notification?.extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString()

    /** The other device. It runs in the same process, with its own core and folder. */
    private class OtherDevice(private val scope: CoroutineScope, private val server: String) {
        private val folder = File(context.cacheDir, "other-${System.nanoTime()}")
        private val saved = mutableMapOf<String, ByteArray>()
        lateinit var session: RelaySession

        suspend fun start() {
            val secrets = object : SecretStore {
                override fun read(name: String) = saved[name]
                override fun write(name: String, value: ByteArray) { saved[name] = value }
                override fun remove(name: String) { saved -= name }
            }
            val files = object : PhoneFiles {
                override fun open(uri: String) = FileInputStream(uri)
                override fun publish(file: File, name: String) = StoredFile(file.copyTo(File(folder, name)).path, name)
                override fun toPng(uri: String) = null
                override fun textIn(png: ByteArray) = ""
            }
            session = RelaySession.open(SessionOptions(folder, "Mac"), secrets, files, scope)
            session.setAppVisible(true)
            session.connect(server)
            scope.launch { while (isActive) { session.tick(); delay(200) } }
        }

        fun file(name: String, content: ByteArray) = File(folder, name).apply { writeBytes(content) }.let { SharedFile(it.path, name, null, null) }
    }

    @Test
    fun hiddenAppReceivesThroughItsNotification() {
        val port = InstrumentationRegistry.getArguments().getString("relayPort")
        assumeNotNull(port)
        if (Build.VERSION.SDK_INT >= 33) instrumentation.uiAutomation.grantRuntimePermission(context.packageName, Manifest.permission.POST_NOTIFICATIONS)
        val server = "http://127.0.0.1:$port"
        val scope = CoroutineScope(Dispatchers.Main)
        val host = onMain { Host.get(context) }
        val model: AppModel = onMain { assertNotNull(host.model(), host.startup.value.toString()) }
        val other = OtherDevice(scope, server)
        var activity: Activity = openActivity()

        // The phone asks to join the group of the other device, which accepts it.
        onMain {
            other.start()
            other.session.createGroup()
            model.devices.useOwnRelay(true)
            model.devices.typeServer(server)
            model.devices.connect()
        }
        waitFor("connection") { model.devices.connection.value.isOnline && model.activity.current.value == null }
        onMain {
            model.devices.typeWord(0, other.session.pairingCode.value!!)
            model.devices.joinGroup()
        }
        waitFor("join request") { other.session.joinRequests.value.size == 1 }
        onMain { other.session.answerJoin(other.session.joinRequests.value.single(), true) }
        waitFor("devices") { (model.devices.group.value as? GroupUi.Member)?.peers?.size == 1 && other.session.peers.value.size == 1 }

        // "Stay reachable" starts the service while the app is visible, and it lives on without a screen.
        onMain { model.settings.stayReachable(true) }
        waitFor("service") { title(service) == "Ready to receive" }
        close(activity)
        waitFor("rest") { !other.session.peers.value.isEmpty() && notification(1) == null }
        Thread.sleep(35_000)
        assertTrue(onMain { model.devices.connection.value.isOnline }, "The hidden app lost its connection.")

        // A file of the group arrives without a question.
        val content = Random.nextBytes(3_000_000)
        val name = "host-${System.nanoTime()}.bin"
        onMain { other.session.send(SharedContent(files = listOf(other.file(name, content))), other.session.peers.value.single()) }
        waitFor("file") { model.history.state.value.rows.any { it.title == name } }
        val entry = model.history.state.value.rows.first { it.title == name }.let { model.history.entry(it.id)!! }
        assertEquals(ClipKind.File, entry.kind)
        assertContentEquals(content, read(Uri.parse(entry.files.single().uri)))
        waitFor("result") { alert?.notification?.extras?.getCharSequence(Notification.EXTRA_TEXT).toString() == "$name saved in Downloads/SendCopy." }
        assertNotNull(alert!!.notification.deleteIntent).send()
        waitFor("dismissed result") { alert == null }

        // Clipboard content of the group arrives in the same way.
        val text = "hello-${System.nanoTime()}"
        onMain { other.session.send(SharedContent(text), other.session.peers.value.single()) }
        waitFor("clipboard") { model.history.state.value.rows.any { it.title == text } }

        // The phone sends a file from the share menu.
        activity = openActivity()
        waitFor("no alerts") { alert == null }
        val shared = sharedFile("sent-$name", "application/octet-stream", content)
        onMain {
            model.send.begin(ShareMenu(context).read(Intent(Intent.ACTION_SEND).putExtra(Intent.EXTRA_STREAM, shared))!!)
            model.send.sendTo((model.devices.group.value as GroupUi.Member).peers.single().id)
        }
        waitFor("sent") { model.transfers.state.value.rows.isEmpty() && other.session.history.current.value.entries.any { it.title == "sent-$name" } }

        // Without a reason the service ends, and the hidden app disconnects.
        onMain { model.settings.stayReachable(false) }
        waitFor("no service") { service == null }
        close(activity)
        waitFor("disconnection") { !model.devices.connection.value.isOnline }
        assertEquals(ConnectionState.Online, other.session.state.value)
        onMain { other.session.close() }
        context.contentResolver.delete(shared, null, null)
        context.contentResolver.delete(Uri.parse(entry.files.single().uri), null, null)
    }
}
