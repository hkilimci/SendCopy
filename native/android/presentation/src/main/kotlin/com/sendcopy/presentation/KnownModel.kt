package com.sendcopy.presentation

import com.sendcopy.domain.Contact
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.KnownDevice
import com.sendcopy.session.RelaySession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** A saved device outside the group. */
data class KnownRow(val peer: PeerRow, val rule: DeviceRule, val tag: String, /** Without a one-time code. */ val canReceive: Boolean) {
    internal constructor(device: KnownDevice) : this(
        PeerRow(device.peer).copy(detail = "${Texts.platform(device.platform)}${state(device)}"), device.rule, device.tag, device.isReachable,
    )

    private companion object {
        fun state(device: KnownDevice) = when {
            device.remoteRule == null -> " · has not saved this phone, needs a one-time code"
            device.remoteRule == DeviceRule.OneTimeCode -> " · receives only with a one-time code"
            !device.isOnline -> " · offline"
            device.remoteRule == DeviceRule.Ask -> " · asks before it receives"
            else -> ""
        }
    }
}

/** A device of the last one-time codes that the user can save. */
data class ContactRow(val id: String, val name: String, val detail: String)

data class KnownUi(
    val rows: List<KnownRow> = emptyList(),
    val suggestions: List<ContactRow> = emptyList(),
    /** Tags that the user can choose without typing. */
    val tags: List<String> = emptyList(),
)

/** Known devices: saved devices outside the group, with a rule for what they send and a tag. */
class KnownModel internal constructor(private val session: RelaySession, private val activity: Activity, scope: CoroutineScope) {
    private val known = session.known
    private val openedId = MutableStateFlow<String?>(null)
    private val tag = MutableStateFlow("")

    val state: StateFlow<KnownUi> = scope.derive(known.devices, known.contacts, session.peers, session.settings) {
        val tags = (known.devices.value.map { it.tag }.filter { it.isNotEmpty() }.sorted() + STANDARD_TAGS).distinctBy { it.lowercase() }
        KnownUi(session.outside().map(::KnownRow), suggestions().map { ContactRow(it.id, it.name, Texts.platform(it.platform)) }, tags)
    }

    /** The device whose settings are open. */
    val opened: StateFlow<KnownRow?> = scope.derive(openedId, known.devices) { device(openedId.value)?.let(::KnownRow) }
    val tagInput: StateFlow<String> = tag.asStateFlow()

    fun save(contactId: String) {
        val contact = known.contacts.value.find { it.id == contactId } ?: return
        activity.run("Saving ${contact.name}…", "${contact.name} saved. You can send to it without a code now.") { known.save(contact) }
    }

    /** The suggestion returns with the next one-time code. */
    fun dismiss(contactId: String) = activity.attempt {
        val current = known.contacts.value.map { it.id }.toSet()
        session.changeSettings { it.copy(dismissedContacts = it.dismissedContacts.intersect(current) + contactId) }
    }

    fun open(id: String) {
        tag.value = device(id)?.tag ?: return
        openedId.value = id
    }

    fun close() {
        openedId.value = null
    }

    fun setRule(rule: DeviceRule) = change { if (it.rule != rule) known.setRule(it, rule) }

    fun typeTag(text: String) {
        tag.value = text.take(KnownDevice.MAX_TAG)
    }

    /** An empty tag removes it. */
    fun saveTag(text: String = tag.value) {
        tag.value = text.trim()
        change { if (it.tag != text.trim()) known.setTag(it, text) }
    }

    /** Gives the device, with its rule and tag, to the other devices of the group. */
    fun forget() {
        val device = device(openedId.value) ?: return
        close()
        activity.run("Deleting ${device.name}…", "${device.name} was deleted.") { known.forget(device) }
    }

    private fun change(action: suspend (KnownDevice) -> Unit) {
        val device = device(openedId.value) ?: return
        activity.run("Saving ${device.name}…") { action(device) }
    }

    private fun device(id: String?) = known.devices.value.find { it.id == id }
    private fun suggestions(): List<Contact> = session.settings.value.dismissedContacts.let { dismissed -> known.contacts.value.filter { it.id !in dismissed } }

    companion object {
        private val STANDARD_TAGS = listOf("Family", "Work", "Friends")

        fun label(rule: DeviceRule) = when (rule) {
            DeviceRule.Ask -> "Ask before receiving"
            DeviceRule.Allow -> "Always allow"
            DeviceRule.OneTimeCode -> "One-time code only"
        }
    }
}

/** Known devices that are not in the group. In the group, the group is the better way. */
internal fun RelaySession.outside(): List<KnownDevice> {
    val members = peers.value.map { it.id }.toSet()
    return known.devices.value.filter { it.id !in members }
}
