package com.sendcopy.presentation

import com.sendcopy.session.RelaySession
import java.time.Clock
import java.time.Duration
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

enum class Section { History, Devices, Transfers, Settings }

/**
 * Everything that the screens and notifications show, and every action of the user. Like the session,
 * there is one for the process, and it belongs to the main thread. So it survives when the phone is
 * turned. Actions return at once, and their result appears in the state or in [activity].
 */
class AppModel(
    private val session: RelaySession, clipboard: Clipboard, scope: CoroutineScope, private val clock: Clock = Clock.systemUTC(), updater: Updater? = null,
) {
    private val scope = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext[Job]))
    private val isVisible = MutableStateFlow(false)
    private val currentSection = MutableStateFlow(if (session.relay.value == null && session.settings.value.server.isEmpty()) Section.Settings else Section.History)
    /** Moments at which texts with a time are computed again. */
    private val minute = MutableStateFlow(clock.instant())
    private val second = MutableStateFlow(clock.instant())

    val activity = Activity(this.scope)
    val history = HistoryModel(session, clipboard, activity, clock, this.scope, minute)
    val devices = DevicesModel(session, activity, this.scope)
    val known = KnownModel(session, activity, this.scope)
    val transfers = TransfersModel(session, activity, clock, this.scope, second)
    val send = SendModel(session, activity, this.scope)
    val settings = SettingsModel(session, activity, this.scope)
    val updates = UpdatesModel(updater, session, activity, clock, this.scope)
    val notifications = Notifications(session, transfers, devices, this.scope, isVisible)
    /** The first start shows the settings, because only the history works without a relay. */
    val section: StateFlow<Section> = currentSection.asStateFlow()

    init {
        this.scope.launch(start = CoroutineStart.UNDISPATCHED) {
            session.notices.collect { if (isVisible.value) activity.note(it) else notifications.tell(it) }
        }
        this.scope.launch(start = CoroutineStart.UNDISPATCHED) {
            // A failure becomes the message, and the item stays in the history.
            session.toCopy.collect { activity.attempt { clipboard.write(it) } }
        }
        val unreadable = session.history.unreadableCount.value
        if (unreadable > 0) activity.note("${Texts.count(unreadable, "history item")} could not be read. Clear the history to delete what cannot be read.")
    }

    fun show(section: Section) {
        currentSection.value = section
    }

    /** The app calls this when its first screen appears and when its last one disappears. */
    fun setVisible(isVisible: Boolean) {
        this.isVisible.value = isVisible
        if (isVisible) notifications.clearNews()
        session.setAppVisible(isVisible)
        updateTime()
    }

    /** The app calls this twice a second while it is visible or its service runs. */
    fun tick() {
        session.tick()
        updates.tick()
        updateTime()
    }

    suspend fun close() {
        session.close()
        scope.cancel()
    }

    private fun updateTime() {
        val now = clock.instant()
        second.value = now
        if (now >= minute.value + TEXT_PAUSE) minute.value = now
    }

    private companion object {
        val TEXT_PAUSE: Duration = Duration.ofSeconds(30)
    }
}
