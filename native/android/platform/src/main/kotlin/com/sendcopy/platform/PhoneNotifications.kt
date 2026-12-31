package com.sendcopy.platform

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.sendcopy.presentation.Alert
import com.sendcopy.presentation.AlertAction
import com.sendcopy.presentation.Section
import com.sendcopy.presentation.ServiceStatus

/** Shows the notifications of `Presentation`. */
class PhoneNotifications(private val context: Context) {
    private val manager = NotificationManagerCompat.from(context)
    private var shown = emptyMap<String, Alert>()

    init {
        manager.createNotificationChannelsCompat(
            listOf(
                channel(INCOMING, NotificationManagerCompat.IMPORTANCE_HIGH, "Incoming", "Another device wants to send something"),
                channel(NEWS, NotificationManagerCompat.IMPORTANCE_DEFAULT, "Results", "What happened while you did not see SendCopy"),
                channel(CONNECTION, NotificationManagerCompat.IMPORTANCE_LOW, "Connection", "SendCopy works in the background"),
            )
        )
        // Left from a process that Android ended. Its offers are read again.
        for (old in manager.activeNotifications) if (old.id == ALERT) manager.cancel(old.tag, old.id)
    }

    /** From Android 13 on the user must allow notifications first. */
    val areAllowed get() = manager.areNotificationsEnabled()

    // Without the permission Android ignores the call. The app shows the same content when it opens.
    @SuppressLint("MissingPermission")
    fun show(alerts: List<Alert>) {
        val next = alerts.associateBy { it.id }
        for (id in shown.keys - next.keys) manager.cancel(id, ALERT)
        for (alert in alerts) if (shown[alert.id] != alert) manager.notify(alert.id, ALERT, build(alert))
        shown = next
    }

    /** The app cannot open itself again after an update. */
    @SuppressLint("MissingPermission")
    fun showUpdate(version: String) = manager.notify(
        UPDATE, builder(NEWS, "SendCopy was updated", "Version $version is ready.").setAutoCancel(true).setContentIntent(openApp(null)).build(),
    )

    fun build(status: ServiceStatus): Notification = builder(CONNECTION, status.title, status.text)
        .setOngoing(true)
        .setCategory(NotificationCompat.CATEGORY_SERVICE)
        .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
        .apply { status.percent?.let { setProgress(100, it, false) } }
        .build()

    private fun build(alert: Alert): Notification = builder(if (alert.isNews) NEWS else INCOMING, alert.title, alert.text)
        .setContentIntent(openApp(alert.section))
        .setAutoCancel(alert.actions.isEmpty())
        .setOnlyAlertOnce(true)
        .setDeleteIntent(AlertReceiver.intent(context, alert.id, null))
        .apply { for (action in alert.actions) addAction(button(alert, action)) }
        .build()

    private fun button(alert: Alert, action: AlertAction): NotificationCompat.Action {
        val label = when (action) {
            AlertAction.Accept -> "Accept"
            AlertAction.AcceptAll -> "Receive all"
            AlertAction.Decline -> "Decline"
        }
        return NotificationCompat.Action.Builder(0, label, AlertReceiver.intent(context, alert.id, action))
            // Only the owner of the phone lets something in, and not everybody who sees its lock screen.
            .setAuthenticationRequired(action != AlertAction.Decline)
            .setShowsUserInterface(false)
            .build()
    }

    private fun builder(channel: String, title: String, text: String) = NotificationCompat.Builder(context, channel)
        .setSmallIcon(R.drawable.ic_notification)
        .setContentTitle(title)
        .setContentText(text)
        .setStyle(NotificationCompat.BigTextStyle().bigText(text))
        .setShowWhen(false)
        .setContentIntent(openApp(Section.Transfers))

    // Android compares the numbers but not the extras, so each kind needs its own number.
    private fun openApp(section: Section?): PendingIntent? = context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
        PendingIntent.getActivity(context, section?.ordinal ?: -1, it.putExtra(EXTRA_SECTION, section?.name), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
    }

    private fun channel(id: String, importance: Int, name: String, description: String) =
        NotificationChannelCompat.Builder(id, importance).setName(name).setDescription(description).build()

    companion object {
        /** The app opens the [Section] with this name. */
        const val EXTRA_SECTION = "com.sendcopy.SECTION"
        private const val INCOMING = "incoming"
        private const val NEWS = "news"
        private const val CONNECTION = "connection"
        private const val ALERT = 1
        private const val UPDATE = 3

        /** The ID of the notification that belongs to [ConnectionService]. */
        internal const val SERVICE = 2

        /** The permission to ask for before the first transfer. Null when it is not needed or already given. */
        fun missingPermission(context: Context): String? {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return null
            return Manifest.permission.POST_NOTIFICATIONS.takeIf { context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        }
    }
}

/** The user tapped a button of a notification, or removed it. */
class AlertReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val alert = intent.data?.schemeSpecificPart ?: return
        val action = intent.action?.let { name -> AlertAction.entries.find { it.name == name } }
        runWithModel(context) { model -> if (action == null) model.notifications.dismiss(alert) else model.notifications.perform(alert, action) }
    }

    companion object {
        /** Without an action it reports that the user removed the notification. */
        internal fun intent(context: Context, alert: String, action: AlertAction?): PendingIntent {
            // Intents with the same address and action would replace each other.
            val intent = Intent(action?.name ?: "Dismiss", Uri.fromParts("alert", alert, null), context, AlertReceiver::class.java)
            return PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        }
    }
}
