package com.sendcopy.domain

import java.time.Instant

enum class MeetingPurpose { Join, Transfer }

/** The guest entered the code that the host shows. */
enum class MeetingRole { Guest, Host }

enum class MeetingStage {
    /** The other device has to act. */
    Waiting,
    /** The user types the number of this phone on the other device. */
    ShowNumber,
    /** The user types the number of the other device here. */
    EnterNumber,
    /** The user says whether the other device has accepted the number. */
    Confirm,
    Finishing,
}

/** This phone and another device get to know each other: one joins the group of the other, or they exchange one item with a code. */
data class Meeting(
    val stage: MeetingStage,
    val purpose: MeetingPurpose,
    val role: MeetingRole,
    /** Six digits. */
    val number: String? = null,
    val deviceName: String? = null,
    /** The one-time code of this phone that the other device used. */
    val code: String? = null,
    /** The user typed the right number here, so the other device needs the next answer. */
    val isNumberAccepted: Boolean = false,
) {
    /** The core tells only the stage. After a scanned code nobody typed a number. */
    fun after(previous: Meeting?) = copy(
        isNumberAccepted = stage == MeetingStage.Finishing && role == MeetingRole.Host && previous != null &&
            (previous.stage == MeetingStage.EnterNumber || previous.isNumberAccepted),
    )

    companion object {
        /** Only the core can read the rest of such a QR code. */
        fun isQrCode(text: String) = text.startsWith("SENDCOPY1:")
    }
}

/** A one-time code, or the number that two devices compare. */
object SixDigits {
    private const val LENGTH = 6

    /** Keeps digits only, so a code that was copied as "123 456" works. */
    fun read(input: String) = input.filter { it in '0'..'9' }.take(LENGTH)
    fun isComplete(input: String) = read(input).length == LENGTH
    fun show(digits: String) = "${digits.take(LENGTH / 2)} ${digits.drop(LENGTH / 2)}"
}

/** A code that this phone shows to another device. [qr] is the text of its QR code, and [code] is for the keyboard. */
data class ShownCode(val qr: String, val code: String, val expires: Instant)
