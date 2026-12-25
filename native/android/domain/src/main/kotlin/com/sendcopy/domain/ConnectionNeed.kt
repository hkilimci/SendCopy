package com.sendcopy.domain

import java.time.Duration
import java.time.Instant

/** A reason to stay connected while the user does not see the app. */
enum class BackgroundWork {
    /** A transfer runs, continues by itself, or its files are being prepared. */
    Transfer,
    /** An offer waits for the user's answer. */
    Offer,
    /** Another device can enter our code, or the file of an entered code is on its way. */
    OneTimeCode,
    /** A member of a group has to accept this phone, and it joins only while it is connected. */
    Joining,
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
         * @param isJoining this phone asked to join a group a short time ago.
         */
        fun of(
            now: Instant,
            isAppVisible: Boolean,
            staysReachable: Boolean = false,
            hasSenders: Boolean = false,
            isJoining: Boolean = false,
            isPreparing: Boolean = false,
            jobs: List<TransferJob> = emptyList(),
            offers: List<IncomingOffer> = emptyList(),
            hasTextOffer: Boolean = false,
            share: OneTimeShare? = null,
            consent: ReceiveConsent? = null,
            offlineSince: Instant? = null,
        ): ConnectionNeed {
            val canContinue = offlineSince == null || now < offlineSince + TRANSFER_PATIENCE
            return ConnectionNeed(isAppVisible, buildSet {
                // A stopped transfer waits for the user and not for the network.
                if (isPreparing || (canContinue && jobs.any { it.problem == null })) add(BackgroundWork.Transfer)
                if (offers.isNotEmpty() || hasTextOffer) add(BackgroundWork.Offer)
                if (share != null || consent?.awaitsCodeTransfer(now) == true) add(BackgroundWork.OneTimeCode)
                if (isJoining) add(BackgroundWork.Joining)
                if (staysReachable && hasSenders) add(BackgroundWork.StayReachable)
            })
        }
    }
}
