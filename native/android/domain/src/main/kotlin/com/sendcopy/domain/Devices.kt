package com.sendcopy.domain

/** What happens when a saved device sends something. Each device decides this for itself, and no other device knows it. */
enum class DeviceRule(val wireName: String) {
    Ask("ask"), Allow("allow"),
    /** Only a new one-time code works. */
    Deny("deny");

    companion object {
        fun of(wireName: String) = entries.find { it.wireName == wireName } ?: Deny
    }
}

/** A saved device. The user can send to it without a code when it has saved this phone too. */
data class KnownDevice(
    val id: String,
    val name: String,
    val platform: String,
    /** This phone can send to it now. */
    val isOnline: Boolean,
    /** What this phone does when the device sends something. */
    val rule: DeviceRule,
    val tag: String = "",
) {
    val peer get() = Peer(id, name, platform, isOnline)

    companion object {
        const val MAX_TAG = 40
    }
}

/** A device that exchanged a one-time code with this phone and can be saved. */
data class Contact(val id: String, val name: String, val platform: String)

/** The group of this phone. */
data class DeviceGroup(
    /** The four words. Null until the relay has told them. */
    val pairingCode: String?,
    /** The other devices. */
    val members: List<Peer>,
    /** Nothing can be sent now, because the core still reads who is in the group, or because of the [warning]. */
    val isStopped: Boolean = false,
    val warning: GroupWarning? = null,
) {
    /** Another device can join now. */
    val isUsable get() = !isStopped && warning == null
}

/** The devices know different versions of the group. [deviceName] is null when it is not clear which device has another one. */
data class GroupWarning(val deviceName: String?)

/** Everything that the core knows about other devices. */
data class DeviceList(val group: DeviceGroup? = null, val saved: List<KnownDevice> = emptyList(), val contacts: List<Contact> = emptyList()) {
    /** Another device can send to this phone without a code. */
    val hasSenders get() = group != null || saved.any { it.rule != DeviceRule.Deny }
}

/** A device that has just joined the group. [addedBy] is null when this phone added it, and then the user can take it back. */
data class Newcomer(val id: String, val name: String, val addedBy: String?)
