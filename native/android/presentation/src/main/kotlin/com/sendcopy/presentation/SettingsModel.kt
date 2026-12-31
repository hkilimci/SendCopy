package com.sendcopy.presentation

import com.sendcopy.domain.ClipHistory
import com.sendcopy.session.Appearance
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

data class SettingsUi(
    val keepDays: Int,
    val staysReachable: Boolean,
    val appearance: Appearance,
    val sharesCopies: Boolean,
    val copiesReceived: Boolean,
)

/** @property group for example `1.2 GB of 5 GB`. */
data class TrafficUi(val group: String, val share: Float, val help: String)

class SettingsModel internal constructor(private val session: RelaySession, private val activity: Activity, scope: CoroutineScope) {
    private val name = MutableStateFlow(session.deviceName)

    val state: StateFlow<SettingsUi> = scope.derive(session.settings) {
        session.settings.value.let { SettingsUi(it.keepDays, it.staysReachable, it.appearance, it.sharesCopies, it.copiesReceived) }
    }
    val nameInput: StateFlow<String> = name.asStateFlow()
    /** The user typed another name and has not saved it. */
    val canRename: StateFlow<Boolean> = scope.derive(name, session.settings) { name.value.trim() != session.deviceName }

    /** Null while the relay does not limit the group. */
    val traffic: StateFlow<TrafficUi?> = scope.derive(session.traffic.usage) {
        session.traffic.usage.value?.let { usage ->
            TrafficUi(
                "${Texts.size(usage.usedBytes)} of ${Texts.size(usage.limitBytes)}",
                usage.share,
                "Resets on ${Texts.day(usage.resets)}. Text, and files between devices on the same network, do not count. When it is used up, files are only sent on the same network.",
            )
        }
    }

    fun refreshTraffic() = session.traffic.refresh()
    fun keepDays(days: Int) = activity.attempt { session.changeSettings { it.copy(keepDays = days) } }
    fun stayReachable(isOn: Boolean) = activity.attempt { session.changeSettings { it.copy(staysReachable = isOn) } }
    fun appearance(appearance: Appearance) = activity.attempt { session.changeSettings { it.copy(appearance = appearance) } }
    fun shareCopies(isOn: Boolean) = activity.attempt { session.changeSettings { it.copy(sharesCopies = isOn) } }
    fun copyReceived(isOn: Boolean) = activity.attempt { session.changeSettings { it.copy(copiesReceived = isOn) } }

    fun typeName(text: String) {
        name.value = text
    }

    /** An empty name returns to the name of the phone. */
    fun rename() = activity.run("Renaming…") {
        session.rename(name.value)
        name.value = session.deviceName
        activity.note("Your other devices see “${session.deviceName}” now.")
    }

    companion object {
        /** Days. 0 is no time limit. */
        val KEEP_CHOICES = listOf(1, 7, 30, 90, 0)
        val HISTORY_LIMITS = "Older items are deleted. Pinned items stay. SendCopy keeps at most ${ClipHistory.MAX_ENTRIES} items or ${Texts.size(ClipHistory.MAX_BYTES)}."
        const val REACHABLE_HELP = "The other devices of your group and your known devices can always send to this phone. Android shows a notification meanwhile, and the battery lasts less long. " +
            "Without it, open SendCopy to receive."
        /** Android gives the clipboard only to the app that the user sees. */
        const val SHARE_HELP = "Text that you copy on this phone goes to your group when you open SendCopy. Images and files are not sent."
        const val PRIVACY = "Encrypted on this phone, and end to end on its way to your other devices. SendCopy reads the clipboard only when you tap Paste, or when copied text goes to your group by itself."
    }
}
