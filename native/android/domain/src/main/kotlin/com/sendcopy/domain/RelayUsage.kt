package com.sendcopy.domain

import java.time.Instant

/** File traffic of the group in this month, on a relay that limits it. Text and files that go directly do not count. */
data class RelayUsage(val usedBytes: Long, val limitBytes: Long, val resets: Instant) {
    /** Used part of the limit, from 0 to 1. */
    val share: Float get() = if (limitBytes > 0) (usedBytes.toDouble() / limitBytes).coerceIn(0.0, 1.0).toFloat() else 1f
}
