package com.sendcopy.platform

import android.app.Notification
import android.app.NotificationManager
import android.bluetooth.BluetoothManager
import android.companion.AssociationInfo
import android.companion.AssociationRequest
import android.companion.BluetoothDeviceFilter
import android.companion.CompanionDeviceManager
import android.content.ComponentName
import android.content.Context
import android.content.IntentSender
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Telephony
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import androidx.annotation.RequiresApi
import androidx.core.app.NotificationCompat
import com.sendcopy.domain.NoticeContent
import com.sendcopy.domain.NoticeMessage
import com.sendcopy.domain.PhoneNotice
import com.sendcopy.presentation.CodeAccess
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Gets the notifications of the messages app, so that the session finds the verification codes in them. */
class CodeListener : NotificationListenerService() {
    override fun onListenerConnected() {
        connected = this
        // Android connects it whenever the access is on. Without the setting it has nothing to do here.
        Host.get(this).withModel { if (!it.autoSend.state.value.isOn) requestUnbind() }
    }

    override fun onListenerDisconnected() {
        connected = null
    }

    override fun onNotificationPosted(notification: StatusBarNotification) {
        val app = Telephony.Sms.getDefaultSmsPackage(this)
        if (notification.packageName != app) return
        val isSummary = notification.notification.flags and Notification.FLAG_GROUP_SUMMARY != 0
        // Its text is read later, when it is clear that the user wants that.
        Host.get(this).sendCode(PhoneNotice(notification.key, app, notification.isOngoing, isSummary) { read(notification.notification) }, setOf(app), nameOf(app))
    }

    private fun read(notification: Notification): NoticeContent {
        fun text(key: String) = notification.extras.getCharSequence(key)?.toString()
        return NoticeContent(
            text(Notification.EXTRA_TITLE).orEmpty(), text(Notification.EXTRA_TEXT), text(Notification.EXTRA_BIG_TEXT),
            notification.extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES).orEmpty().map { it?.toString().orEmpty() },
            NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(notification)?.messages.orEmpty()
                .map { NoticeMessage(it.text?.toString().orEmpty(), it.person?.name?.toString()) },
        )
    }

    private fun nameOf(app: String) = try {
        packageManager.getApplicationLabel(packageManager.getApplicationInfo(app, 0)).toString()
    } catch (_: PackageManager.NameNotFoundException) {
        ""
    }

    companion object {
        private var connected: CodeListener? = null

        fun component(context: Context) = ComponentName(context, CodeListener::class.java)

        /** Changes nothing when it is connected already, so no message gets lost. */
        internal fun connect(context: Context) = requestRebind(component(context))

        internal fun disconnect() {
            connected?.requestUnbind()
        }

        /** Android decides whether it trusts a listener when it connects it, so a new pairing counts only after another connection. */
        internal fun reconnect(context: Context) {
            disconnect()
            connect(context)
        }
    }
}

/** What Android allows for the verification codes, and the pairing that it wants for them. */
class PhoneCodeAccess(private val context: Context) {
    private val current = MutableStateFlow(read())
    val state: StateFlow<CodeAccess> = current.asStateFlow()

    /** Android does not tell about a change, so the app calls this when the user returns to it. */
    fun update() {
        current.value = read()
    }

    /** Looks for computers with Bluetooth. [show] opens the list of Android, where the user chooses one. */
    @RequiresApi(Build.VERSION_CODES.VANILLA_ICE_CREAM)
    fun pair(show: (IntentSender) -> Unit, fail: (String) -> Unit) {
        val manager = context.getSystemService(CompanionDeviceManager::class.java) ?: return fail("This phone cannot be paired with a computer.")
        if (context.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled != true) return fail("Turn on Bluetooth first.")
        val request = AssociationRequest.Builder().addDeviceFilter(BluetoothDeviceFilter.Builder().build()).build()
        manager.associate(request, context.mainExecutor, object : CompanionDeviceManager.Callback() {
            override fun onAssociationPending(sender: IntentSender) = show(sender)

            override fun onAssociationCreated(association: AssociationInfo) {
                update()
                CodeListener.reconnect(context)
            }

            override fun onFailure(error: CharSequence?) {
                if (error.toString() !in CANCELLED) fail("No computer was found. Open the Bluetooth settings of the computer and try again.")
            }
        })
    }

    private fun read(): CodeAccess {
        val canRead = context.getSystemService(NotificationManager::class.java).isNotificationListenerAccessGranted(CodeListener.component(context))
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM) return CodeAccess(canRead)
        return CodeAccess(canRead, needsPairing = true, isPaired = context.getSystemService(CompanionDeviceManager::class.java)?.myAssociations.orEmpty().isNotEmpty())
    }

    private companion object {
        /** The user closed the list. */
        val CANCELLED = setOf("canceled", "user_rejected")
    }
}
