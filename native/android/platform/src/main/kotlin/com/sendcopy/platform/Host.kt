package com.sendcopy.platform

import android.app.Activity
import android.app.Application
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import androidx.annotation.MainThread
import com.sendcopy.domain.PhoneNotice
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.Updater
import com.sendcopy.session.ConnectionState
import com.sendcopy.session.RelaySession
import com.sendcopy.session.SessionOptions
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** Reading the saved data takes a moment, and it can fail. */
sealed interface Startup {
    data object Running : Startup
    class Ready(val model: AppModel) : Startup
    /** For example a damaged key. The saved data stays as it is. */
    data class Failed(val message: String) : Startup
}

/** Holds the one [AppModel] of the process, and connects it to Android. The application calls [get] in its `onCreate`. */
class Host private constructor(private val context: Application, private val updater: Updater?) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val progress = MutableStateFlow<Startup>(Startup.Running)
    private val isVisible = MutableStateFlow(false)
    private var visibleActivities = 0

    val startup: StateFlow<Startup> = progress.asStateFlow()
    internal val notifications = PhoneNotifications(context)
    val codeAccess = PhoneCodeAccess(context)
    /** From Android 13 on the user must allow them, and can turn them off at any time. */
    val areNotificationsAllowed get() = notifications.areAllowed

    init {
        context.registerActivityLifecycleCallbacks(Visibility())
        start()
    }

    /** Reads the saved data. The app offers this again after a failure. */
    fun start() {
        if (progress.value is Startup.Ready) return
        progress.value = Startup.Running
        scope.launch {
            try {
                val folder = context.noBackupFilesDir
                val storage = SharedStorage(context)
                val session = RelaySession.open(SessionOptions(File(folder, "data"), deviceName()), KeystoreSecrets(File(folder, "secrets")), storage, scope)
                val model = AppModel(session, PhoneClipboard(context, storage), scope, updater = updater, codeAccess = codeAccess.state)
                // The first tick finds out what there is to do, also when no screen is visible. A service that
                // Android has restarted waits for this answer. If it stopped too early, it could not start again.
                model.tick()
                model.notifications.service.first { (it != null) == session.need.value.isServiceNeeded }
                progress.value = Startup.Ready(model)
                run(session, model)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                progress.value = Startup.Failed(error.message ?: "SendCopy cannot start.")
            }
        }
    }

    /** Null when the start failed. */
    internal suspend fun model(): AppModel? = (startup.first { it != Startup.Running } as? Startup.Ready)?.model

    /** Runs [action] when the start is complete. It lives as long as the process. */
    fun withModel(action: suspend (AppModel) -> Unit) {
        scope.launch { model()?.let { action(it) } }
    }

    /** Keeps the processor awake until the code is sent or given up, because the screen can be off. */
    internal fun sendCode(notice: PhoneNotice, apps: Set<String>, appName: String) {
        val wakeLock = context.getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SendCopy:code")
        wakeLock.acquire(CODE_LIMIT)
        scope.launch {
            try {
                model()?.autoSend?.take(notice, apps, appName)
            } finally {
                if (wakeLock.isHeld) wakeLock.release()
            }
        }
    }

    /** Does nothing when there is no work. */
    internal fun startService() {
        val model = (progress.value as? Startup.Ready)?.model ?: return
        if (model.notifications.service.value != null) ConnectionService.start(context)
    }

    /** Android restarted the process for the service, but does not let the service run. */
    internal fun reportRefusedService() {
        scope.launch { model()?.notifications?.reportRefusedService() }
    }

    private fun run(session: RelaySession, model: AppModel) {
        scope.launch { isVisible.collect { if (it != session.need.value.isAppVisible) model.setVisible(it) } }
        scope.launch { model.notifications.alerts.collect(notifications::show) }
        scope.launch {
            model.autoSend.state.map { it.isOn }.distinctUntilChanged().collect { if (it) CodeListener.connect(context) else CodeListener.disconnect() }
        }
        // The second try is for a start that Android refused in the background.
        scope.launch {
            combine(model.notifications.service, isVisible) { status, isVisible -> Pair(status != null, isVisible) }.distinctUntilChanged().collect { startService() }
        }
        scope.launch {
            combine(isVisible, model.notifications.service, session.state) { isVisible, service, state ->
                isVisible || service != null || state != ConnectionState.Disconnected
            }.distinctUntilChanged().collectLatest { isActive ->
                while (isActive) {
                    model.tick()
                    delay(TICK_PAUSE)
                }
            }
        }
    }

    /** The name that the user gave the phone. */
    private fun deviceName() = Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)?.ifBlank { null } ?: Build.MODEL

    private inner class Visibility : Application.ActivityLifecycleCallbacks {
        override fun onActivityStarted(activity: Activity) {
            visibleActivities++
            isVisible.value = true
        }

        override fun onActivityStopped(activity: Activity) {
            visibleActivities--
            // When the phone is turned, a new activity follows at once.
            if (visibleActivities == 0 && !activity.isChangingConfigurations) isVisible.value = false
        }

        override fun onActivityCreated(activity: Activity, state: Bundle?) = Unit
        override fun onActivityResumed(activity: Activity) = Unit
        override fun onActivityPaused(activity: Activity) = Unit
        override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) = Unit
        override fun onActivityDestroyed(activity: Activity) = Unit
    }

    companion object {
        private const val TICK_PAUSE = 500L
        /** A little longer than a code is worth sending. */
        private const val CODE_LIMIT = 90_000L
        private var instance: Host? = null

        /** Only the application can give an [updater], because it makes the first call. */
        @MainThread
        fun get(context: Context, updater: Updater? = null): Host = instance ?: Host(context.applicationContext as Application, updater).also { instance = it }
    }
}

/** Android gives a receiver about ten seconds, and may end the process afterwards. */
internal fun BroadcastReceiver.runWithModel(context: Context, action: (AppModel) -> Unit) {
    val pending = goAsync()
    CoroutineScope(Dispatchers.Main).launch {
        try {
            withTimeoutOrNull(RECEIVER_PATIENCE) { Host.get(context).model()?.let(action) }
            // The next tick finds the new work. The service then keeps the process alive, and Android allows its start now.
            delay(START_TIME)
            Host.get(context).startService()
        } finally {
            pending.finish()
        }
    }
}

private const val RECEIVER_PATIENCE = 7_000L
private const val START_TIME = 1_500L

/** Continues "Stay reachable" and interrupted transfers after the phone was restarted or the app was updated. */
class StartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        // The update ended the app, maybe while the user looked at it.
        if (intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) GitHubUpdater.installed(context)?.let(Host.get(context).notifications::showUpdate)
        // Opening the session is enough. It then starts the service when there is something to do.
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) runWithModel(context) {}
    }
}
