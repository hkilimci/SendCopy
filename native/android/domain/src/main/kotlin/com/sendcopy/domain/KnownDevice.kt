package com.sendcopy.domain

/** What happens when a known device sends something. Each device decides this for itself. */
enum class DeviceRule(val wireName: String) {
    Ask("ask"), Allow("allow"),
    /** Only a new one-time code works. */
    OneTimeCode("oneTimeCode");

    companion object {
        /** Older entries can carry `deny`, which now also means that only a code works. */
        fun of(wireName: String) = entries.find { it.wireName == wireName } ?: OneTimeCode
    }
}

/** A saved device outside the group. */
data class KnownDevice(
    val id: String,
    val name: String,
    val platform: String,
    val isOnline: Boolean,
    /** What this phone does when the device sends something. */
    val rule: DeviceRule,
    /** What the device does when this phone sends something. Null until the device has saved this phone too. */
    val remoteRule: DeviceRule?,
    val tag: String = "",
) {
    /** The device takes content from this phone without a code. */
    val isReachable get() = remoteRule == DeviceRule.Ask || remoteRule == DeviceRule.Allow
    val peer get() = Peer(id, name, platform, isOnline, TransferRoute.Known)

    companion object {
        const val MAX_TAG = 40
    }
}

/** A device that exchanged a one-time code with this phone and can be saved. */
data class Contact(val deviceId: String, val name: String, val platform: String, val fingerprint: String, val metAt: String) {
    /** A new code brings back a suggestion that the user has dismissed. */
    val id get() = "$deviceId|$metAt"
}

/** A device that entered the pairing code of this group and waits for a member. */
data class JoinRequest(val deviceId: String, val name: String, val platform: String)
