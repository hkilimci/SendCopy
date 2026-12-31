package com.sendcopy.platform

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.sendcopy.presentation.ServiceStatus
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/** Keeps the process and its network alive while there is work and the user does not see the app. It stops by itself. */
class ConnectionService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val wakeLock by lazy { getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SendCopy:transfer").apply { setReferenceCounted(false) } }
    private var lastStart = 0
    private var isFollowing = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        lastStart = startId
        val host = Host.get(this)
        val status = (host.startup.value as? Startup.Ready)?.model?.notifications?.service?.value
        // Android requires the notification within seconds, also when the work is already over.
        if (!show(host, status ?: ServiceStatus("SendCopy", "Starting…"))) {
            host.reportRefusedService()
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (isFollowing) {
            if (status == null) finish()
        } else {
            isFollowing = true
            scope.launch { follow(host) }
        }
        // Android starts the service again after it ended the process.
        return START_STICKY
    }

    override fun onDestroy() {
        scope.cancel()
        if (wakeLock.isHeld) wakeLock.release()
    }

    private suspend fun follow(host: Host) {
        val model = host.model() ?: return finish()
        model.notifications.service.collect { status ->
            if (status == null) finish() else show(host, status)
            // The processor would sleep in the middle of a transfer when the screen is off.
            if (status?.isTransferring == true) wakeLock.acquire(WAKE_LIMIT) else if (wakeLock.isHeld) wakeLock.release()
        }
    }

    private fun show(host: Host, status: ServiceStatus): Boolean = try {
        ServiceCompat.startForeground(this, PhoneNotifications.SERVICE, host.notifications.build(status), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        true
    } catch (_: IllegalStateException) {
        // Android does not allow it from the background. The next visit of the user starts the service.
        false
    }

    /** A newer start keeps the service. */
    private fun finish() {
        if (stopSelfResult(lastStart)) ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
    }

    companion object {
        /** Each change of the progress starts this time again. */
        private const val WAKE_LIMIT = 30 * 60 * 1000L

        internal fun start(context: Context) {
            try {
                ContextCompat.startForegroundService(context, Intent(context, ConnectionService::class.java))
            } catch (_: IllegalStateException) {
                // Not allowed from the background. The host tries again when the user returns.
                Host.get(context).reportRefusedService()
            }
        }
    }
}
