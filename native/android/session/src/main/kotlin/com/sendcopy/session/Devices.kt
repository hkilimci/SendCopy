package com.sendcopy.session

import com.sendcopy.domain.Contact
import com.sendcopy.domain.DeviceGroup
import com.sendcopy.domain.DeviceList
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.GroupWarning
import com.sendcopy.domain.KnownDevice
import com.sendcopy.domain.Newcomer
import com.sendcopy.domain.Peer
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.put

/** The group of this phone and the saved devices. The core keeps both and tells them while it runs, also when the relay does not answer for a moment. */
class Devices internal constructor(private val core: Core, private val background: Background, private val whenRead: suspend (DeviceList) -> Unit) {
    private val current = MutableStateFlow(DeviceList())
    private val shownNewcomers = MutableStateFlow(emptyList<Newcomer>())
    /** Also those that the member list does not have yet, because the event can come first. */
    private var joined = emptyList<Newcomer>()
    /** Changes when the connection ends, so that a late answer is not used. */
    private var connection = 0

    val list: StateFlow<DeviceList> = current.asStateFlow()
    /** Devices that joined the group, until the user has seen it. */
    val newcomers: StateFlow<List<Newcomer>> = shownNewcomers.asStateFlow()

    internal val members get() = current.value.group?.members.orEmpty()

    /** Creates a group with only this phone in it. */
    suspend fun createGroup() = change("create_group")
    suspend fun leaveGroup() = change("leave_group")

    /** Works also when the relay does not answer. The other devices still see this phone in their group. */
    suspend fun forgetGroup() = change("forget_group")
    suspend fun remove(peer: Peer) = change("remove_device") { put("deviceId", peer.id) }

    /** Takes back that this phone added a device. */
    suspend fun undoJoin(newcomer: Newcomer) {
        change("undo_join") { put("deviceId", newcomer.id) }
        dismiss(newcomer)
    }

    fun dismiss(newcomer: Newcomer) {
        joined = joined.filter { it.id != newcomer.id }
        showNewcomers()
    }

    suspend fun save(contact: Contact) = change("save_device") {
        put("deviceId", contact.id)
        put("rule", DeviceRule.Ask.wireName)
    }

    suspend fun setRule(device: KnownDevice, rule: DeviceRule) = change("update_device") {
        put("deviceId", device.id)
        put("rule", rule.wireName)
    }

    /** An empty tag removes it. */
    suspend fun setTag(device: KnownDevice, tag: String) = change("update_device") {
        put("deviceId", device.id)
        put("tag", tag.trim().take(KnownDevice.MAX_TAG))
    }

    suspend fun forget(device: KnownDevice) = change("forget_device") { put("deviceId", device.id) }

    internal suspend fun refresh() {
        val now = connection
        val answer = try {
            core.call(request("devices"), CoreLane.Local)
        } catch (_: CoreFailure) {
            // The next connection or event reads the list again.
            return
        }
        if (now != connection) return
        val list = parse(answer)
        current.value = list
        if (list.group == null) joined = emptyList()
        showNewcomers()
        whenRead(list)
    }

    /** The event `member-added`. */
    internal suspend fun welcome(data: JsonElement) {
        val id = data.text("deviceId") ?: return
        joined = joined.filter { it.id != id } + Newcomer(id, data.text("deviceName") ?: UNNAMED, data.text("addedBy"))
        refresh()
    }

    private fun showNewcomers() {
        shownNewcomers.value = joined.filter { device -> members.any { it.id == device.id } }
    }

    internal fun offline() {
        connection++
        current.value = DeviceList()
        showNewcomers()
    }

    /** Reads the list again also after a failure, because something may have changed. */
    private suspend fun change(op: String, fields: JsonObjectBuilder.() -> Unit = {}) = background.complete {
        try {
            core.call(request(op, fields))
        } finally {
            refresh()
        }
        Unit
    }

    private companion object {
        /** A device without a name. The core did not get its card yet. */
        const val UNNAMED = "Device"

        fun parse(answer: JsonElement): DeviceList {
            val group = ((answer as? JsonObject)?.get("group") as? JsonObject)?.let { group ->
                val warning = (group["warning"] as? JsonObject)?.let { GroupWarning(it.text("deviceName")) }
                DeviceGroup(group.text("pairingCode"), group.list("members").orEmpty().mapNotNull(::parsePeer), group.flag("isStopped") == true, warning)
            }
            return DeviceList(group, answer.list("saved").orEmpty().mapNotNull(::parseKnown), answer.list("contacts").orEmpty().mapNotNull(::parseContact))
        }

        fun parsePeer(device: JsonElement): Peer? =
            Peer(device.text("deviceId") ?: return null, device.text("deviceName") ?: UNNAMED, device.text("platform").orEmpty(), device.flag("isConnected") == true)

        fun parseKnown(device: JsonElement): KnownDevice? = parsePeer(device)?.let {
            KnownDevice(it.id, it.name, it.platform, it.isOnline, DeviceRule.of(device.text("rule").orEmpty()), device.text("tag").orEmpty())
        }

        fun parseContact(device: JsonElement): Contact? = parsePeer(device)?.let { Contact(it.id, it.name, it.platform) }
    }
}
