package com.sendcopy.session

import com.sendcopy.domain.RelayUsage
import java.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.JsonElement

/** How much file traffic the relay still allows. */
class RelayTraffic internal constructor(private val core: Core, private val background: Background) {
    private val current = MutableStateFlow<RelayUsage?>(null)
    /** Changes when the connection ends, so that a late answer is not used. */
    private var connection = 0

    /** Null without a connection and on a relay without limits. */
    val usage: StateFlow<RelayUsage?> = current.asStateFlow()

    fun refresh() = background.launch {
        val now = connection
        try {
            val answer = core.call(request("relay_usage"))
            if (now == connection) current.value = parse(answer)
        } catch (_: CoreFailure) {
            // Only for information. The next look asks again.
        }
    }

    /** The relay sends it once, when the group has used most of its limit. */
    internal fun warn(data: JsonElement) {
        current.value = parse(data) ?: return
        background.notify("Your group has used most of its relay traffic for this month. Files between devices on the same network do not count.")
    }

    internal fun offline() {
        connection++
        current.value = null
    }

    private fun parse(data: JsonElement): RelayUsage? {
        val limit = data.number("groupLimit")?.toLong() ?: return null
        return RelayUsage(data.number("groupBytes")?.toLong() ?: return null, limit, Instant.ofEpochMilli(data.number("resetsAt")?.toLong() ?: return null))
    }
}
