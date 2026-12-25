package com.sendcopy.session

import com.sendcopy.domain.Contact
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.KnownDevice
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject

/** Saved devices outside the group. The relay keeps the list, so it is known only while this phone is connected. */
class KnownDevices internal constructor(private val core: Core, private val background: Background, private val whenRead: suspend (List<KnownDevice>) -> Unit) {
    private val saved = MutableStateFlow(emptyList<KnownDevice>())
    private val met = MutableStateFlow(emptyList<Contact>())
    /** Changes when the connection ends, so that a late answer is not used. */
    private var connection = 0

    val devices: StateFlow<List<KnownDevice>> = saved.asStateFlow()
    /** Devices of the last one-time codes that are not saved yet. */
    val contacts: StateFlow<List<Contact>> = met.asStateFlow()

    suspend fun save(contact: Contact) = change {
        core.call(request("add_known_device") {
            putJsonObject("device") {
                put("deviceId", contact.deviceId)
                put("deviceName", contact.name)
                put("platform", contact.platform)
            }
            put("fingerprint", contact.fingerprint)
            put("action", DeviceRule.Ask.wireName)
        })
        met.update { contacts -> contacts.filter { it.deviceId != contact.deviceId } }
    }

    suspend fun setRule(device: KnownDevice, rule: DeviceRule) = change {
        core.call(request("update_known_device") {
            put("knownDeviceId", device.id)
            put("action", rule.wireName)
        })
    }

    /** An empty tag removes it. */
    suspend fun setTag(device: KnownDevice, tag: String) = change {
        core.call(request("update_known_device") {
            put("knownDeviceId", device.id)
            put("tag", tag.trim().take(KnownDevice.MAX_TAG))
        })
    }

    suspend fun forget(device: KnownDevice) = change {
        core.call(request("delete_known_device") { put("knownDeviceId", device.id) })
        saved.update { devices -> devices.filter { it.id != device.id } }
    }

    internal suspend fun refresh() {
        val current = connection
        try {
            val devices = core.call(request("known_devices"))
            if (current == connection) {
                saved.value = (devices as? JsonArray).orEmpty().mapNotNull(::parseDevice)
                whenRead(saved.value)
            }
            val contacts = core.call(request("contacts"))
            if (current == connection) met.value = (contacts as? JsonArray).orEmpty().mapNotNull(::parseContact)
        } catch (_: CoreFailure) {
            // The next connection or event reads the lists again.
        }
    }

    internal fun offline() {
        connection++
        saved.value = emptyList()
        met.value = emptyList()
    }

    /** Reads the lists again also after a failure, because the relay may have changed them. */
    private suspend fun change(action: suspend () -> Unit) = background.complete {
        try {
            action()
        } finally {
            background.launch { refresh() }
        }
    }

    private companion object {
        fun parseDevice(device: JsonElement): KnownDevice? {
            val id = device.text("knownDeviceId") ?: return null
            return KnownDevice(
                id, device.text("knownDeviceName") ?: "Device", device.text("knownDevicePlatform").orEmpty(),
                ((device as JsonObject)["isConnected"] as? JsonPrimitive)?.booleanOrNull == true,
                DeviceRule.of(device.text("action").orEmpty()), device.text("remoteAction")?.let(DeviceRule::of), device.text("tag").orEmpty(),
            )
        }

        fun parseContact(contact: JsonElement): Contact? = Contact(
            contact.text("deviceId") ?: return null, contact.text("deviceName") ?: "Device", contact.text("platform").orEmpty(),
            contact.text("fingerprint").orEmpty(), contact.text("metAt").orEmpty(),
        )
    }
}
