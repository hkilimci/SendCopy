package com.sendcopy.presentation

import com.sendcopy.domain.AppVersion
import com.sendcopy.session.AppRelease
import com.sendcopy.session.RelaySession
import java.time.Clock
import java.time.Duration
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch

/** Gets new versions of the app from where they are published. */
interface Updater {
    val version: AppVersion

    /** Null when nothing is published for phones. */
    suspend fun newest(): AppRelease?

    /**
     * Downloads [release] and gives it to Android, which can ask the user first. A successful update ends
     * the process, so this only returns when the user refused it.
     */
    suspend fun install(release: AppRelease, progress: (Float) -> Unit)
}

sealed interface UpdateStatus {
    data object Idle : UpdateStatus
    data object Checking : UpdateStatus
    /** This is the newest version. */
    data object Current : UpdateStatus
    data class Failed(val message: String) : UpdateStatus
    data class Downloading(val percent: Int) : UpdateStatus
    /** Android has the new version. It can still wait for an answer of the user, who can also have left its question. */
    data object Installing : UpdateStatus
}

/** @property available the newer version, for example `1.4.2`. */
data class UpdatesUi(val isAutomatic: Boolean, val available: String?, val size: String, val status: UpdateStatus)

/** Looks for a new version, and installs it when the user asks for it. */
class UpdatesModel internal constructor(
    private val updater: Updater?, private val session: RelaySession, private val activity: Activity, private val clock: Clock, private val scope: CoroutineScope,
) {
    private val release = MutableStateFlow<AppRelease?>(null)
    private val status = MutableStateFlow<UpdateStatus>(UpdateStatus.Idle)
    private var work: Job? = null
    private var nextCheck = clock.instant() + FIRST_PAUSE

    /** Null for a copy that something else updates, such as Google Play. */
    val state: StateFlow<UpdatesUi?> = scope.derive(release, status, session.settings) {
        if (updater == null) null
        else UpdatesUi(session.settings.value.checksForUpdates, release.value?.version?.toString(), release.value?.let { Texts.size(it.size) }.orEmpty(), status.value)
    }

    fun checkAutomatically(isOn: Boolean) = activity.attempt { session.changeSettings { it.copy(checksForUpdates = isOn) } }

    /** Checks once a day. Nobody asked for this check, so its problems are not shown. */
    internal fun tick() {
        if (updater == null || !session.settings.value.checksForUpdates || clock.instant() < nextCheck || work?.isActive == true) return
        check(updater, isQuiet = true)
    }

    fun check() {
        if (updater != null && work?.isActive != true) check(updater, isQuiet = false)
    }

    private fun check(updater: Updater, isQuiet: Boolean) {
        // GitHub counts the requests of a network for one hour.
        nextCheck = clock.instant() + PAUSE_AFTER_PROBLEM
        if (!isQuiet) status.value = UpdateStatus.Checking
        work = scope.launch {
            try {
                release.value = updater.newest()?.takeIf { it.version > updater.version }
                nextCheck = clock.instant() + PAUSE
                status.value = if (isQuiet || release.value != null) UpdateStatus.Idle else UpdateStatus.Current
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (!isQuiet) fail(error)
            }
        }
    }

    /** Also starts again when the user left the question of Android without an answer. */
    fun install() {
        val updater = updater ?: return
        val release = release.value ?: return
        if (work?.isActive == true && status.value != UpdateStatus.Installing) return
        val previous = work
        status.value = UpdateStatus.Downloading(0)
        work = scope.launch {
            try {
                // Both would write the same file.
                previous?.cancelAndJoin()
                updater.install(release) { status.value = if (it < 1) UpdateStatus.Downloading((it * 100).toInt()) else UpdateStatus.Installing }
                status.value = UpdateStatus.Idle
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                fail(error)
            }
        }
    }

    fun cancel() {
        work?.cancel()
        status.value = UpdateStatus.Idle
    }

    private fun fail(error: Exception) {
        status.value = UpdateStatus.Failed(error.message ?: "Something went wrong.")
    }

    private companion object {
        /** The start has more important work. */
        val FIRST_PAUSE: Duration = Duration.ofSeconds(10)
        val PAUSE: Duration = Duration.ofDays(1)
        val PAUSE_AFTER_PROBLEM: Duration = Duration.ofHours(1)
    }
}
