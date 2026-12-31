package com.sendcopy.domain

import java.time.Duration
import java.time.Instant

/** A reason to stay connected while the user does not see the app. */
enum class BackgroundWork {
    /** A transfer runs, continues by itself, or its files are being prepared. */
    Transfer,
    /** An offer waits for the user's answer. */
    Offer,
    /** Another device can use our code, or the content of an entered code is on its way. */
    OneTimeCode,
    /** One device joins the group of the other, and both must be connected. */
    Joining,
    /** A verification code is on its way to a computer. */
    AutoSend,
    /** The user turned on "Stay reachable". */
    StayReachable,
}

/**
 * Decides whether the phone needs a connection now. Android stops the network of an app that the
 * user does not see, unless a foreground service with a notification runs. That costs battery, so
 * the service runs only while there is a reason for it.
 */
data class ConnectionNeed(val isAppVisible: Boolean, val work: Set<BackgroundWork>) {
    val isConnectionNeeded get() = isAppVisible || work.isNotEmpty()

    /** True also while the app is visible, because Android does not let an app start the service later from the background. */
    val isServiceNeeded get() = work.isNotEmpty()

    companion object {
        /** The relay ends an accepted transfer after this time without progress. */
        private val TRANSFER_PATIENCE: Duration = Duration.ofMinutes(10)

        /**
         * @param offlineSince when the connection was lost. Null while it works.
         * @param jobs the transfers of the current relay. Others cannot continue on this connection.
         * @param share our own one-time code, if there is one.
         * @param hasSenders a group or a known device can send to this phone.
         * @param meeting the device that this phone gets to know now.
         * @param awaitsContent the content of an entered one-time code did not arrive yet.
         * @param hasVerificationCode a code waits for a computer.
         */
        fun of(
            now: Instant,
            isAppVisible: Boolean,
            staysReachable: Boolean = false,
            hasSenders: Boolean = false,
            meeting: Meeting? = null,
            isPreparing: Boolean = false,
            jobs: List<TransferJob> = emptyList(),
            offers: List<IncomingOffer> = emptyList(),
            hasTextOffer: Boolean = false,
            share: OneTimeShare? = null,
            awaitsContent: Boolean = false,
            hasVerificationCode: Boolean = false,
            offlineSince: Instant? = null,
        ): ConnectionNeed {
            val canContinue = offlineSince == null || now < offlineSince + TRANSFER_PATIENCE
            return ConnectionNeed(isAppVisible, buildSet {
                // A stopped transfer waits for the user and not for the network.
                if (isPreparing || (canContinue && jobs.any { it.problem == null })) add(BackgroundWork.Transfer)
                if (offers.isNotEmpty() || hasTextOffer) add(BackgroundWork.Offer)
                if (share != null || awaitsContent || meeting?.purpose == MeetingPurpose.Transfer) add(BackgroundWork.OneTimeCode)
                if (meeting?.purpose == MeetingPurpose.Join) add(BackgroundWork.Joining)
                if (hasVerificationCode) add(BackgroundWork.AutoSend)
                if (staysReachable && hasSenders) add(BackgroundWork.StayReachable)
            })
        }
    }
}
