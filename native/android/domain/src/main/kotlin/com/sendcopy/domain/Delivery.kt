package com.sendcopy.domain

/** What became of a text or a verification code for one device. */
enum class Delivery(val wireName: String) {
    Received("received"),
    /** The user of the other device has to agree first. */
    Waiting("waiting"),
    Accepted("accepted"),
    Declined("declined"),
    /** No receipt came. It may have arrived or not. */
    Unconfirmed("unconfirmed"),
    Offline("offline");

    /** What the user should know. Null when there is no problem. */
    fun problem(deviceName: String): String? = when (this) {
        Received, Accepted -> null
        Waiting -> "$deviceName has to accept the text."
        Declined -> "$deviceName declined the text."
        Unconfirmed -> "$deviceName may not have received the text."
        Offline -> "$deviceName is offline."
    }

    companion object {
        fun of(wireName: String?) = entries.find { it.wireName == wireName } ?: Unconfirmed
    }
}
