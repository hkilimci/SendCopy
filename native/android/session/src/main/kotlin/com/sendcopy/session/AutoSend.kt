package com.sendcopy.session

import com.sendcopy.domain.CodeOrder
import com.sendcopy.domain.Delivery
import com.sendcopy.domain.DeviceList
import com.sendcopy.domain.Peer
import com.sendcopy.domain.PhoneNotice
import com.sendcopy.domain.SeenCodes
import com.sendcopy.domain.adding
import com.sendcopy.domain.next
import java.time.Clock
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.put

/** What one computer answered to a test code. */
data class TestAnswer(val deviceName: String, val state: Delivery)

/**
 * Sends the verification code of a message to the computers that the user has chosen. The rest of the message stays on the
 * phone. Neither the message nor the code is written to the disk or into a log.
 */
class AutoSend internal constructor(
    private val core: Core,
    private val settings: StateFlow<SessionSettings>,
    private val devices: StateFlow<DeviceList>,
    private val relay: StateFlow<String?>,
    private val state: StateFlow<ConnectionState>,
    private val clock: Clock,
    private val background: Background,
    /** A code needs a connection now. */
    private val whenNeeded: () -> Unit,
) {
    private val seen = SeenCodes()
    private val orders = MutableStateFlow(emptyList<CodeOrder>())
    private val recognizing = Mutex()

    private var tests = 0

    /** Without the connection nobody hears whether a code has arrived. */
    internal val isSending get() = orders.value.isNotEmpty() || tests > 0

    /** The user can change this at any time, also while a code waits. Without a relay the phone stays offline, because the user wants that. */
    private val wanted get() = settings.value.run { if (sendsCodes && relay.value != null) codeReceivers else emptySet() }

    /**
     * Returns when the code of this notification is sent or given up. Null when there is none that the user wants to send.
     * @param apps the apps whose messages the user wants.
     * @param appName for the computer.
     */
    suspend fun take(notice: PhoneNotice, apps: Set<String>, appName: String): CodeOrder? = background.complete {
        // A computer that the user chooses later does not get the codes of earlier messages.
        val receivers = wanted
        if (receivers.isEmpty() || !notice.counts(apps)) return@complete null
        // One after another, because a newer code must not come before an older one.
        val order = recognizing.withLock {
            val content = notice.read()
            val code = seen.newest(notice.key, content.texts.mapNotNull { find(it) }) ?: return@complete null
            val left = receivers.intersect(wanted)
            if (left.isEmpty()) return@complete null
            CodeOrder(notice.key, code, content.source, appName, left, clock.instant()).also { orders.value = orders.value.adding(it) }
        }
        whenNeeded()
        tick()
        orders.first { order !in it }
        order
    }

    /** Android did not let the service run, so the codes that wait now can get lost. */
    fun reportRefusal() {
        for (order in orders.value) order.isRefused = true
    }

    /** Asks each chosen computer whether it takes codes from this phone. */
    suspend fun test(): List<TestAnswer> = background.complete {
        if (state.value != ConnectionState.Online) throw SessionException("SendCopy is not connected.")
        val receivers = computers().filter { it.id in settings.value.codeReceivers }
        if (receivers.isEmpty()) throw SessionException("Choose a computer first.")
        tests++
        try {
            coroutineScope { receivers.map { async { TestAnswer(it.name, send(it.id, TEST_CODE, "Test", "SendCopy")) } }.awaitAll() }
        } finally {
            tests--
        }
    }

    /** The members of the group that can put a code on their clipboard. */
    internal fun computers(): List<Peer> = devices.value.group?.members.orEmpty().filter { it.isComputer }

    internal fun tick() {
        val now = clock.instant()
        for (order in orders.value) order.keep(wanted)
        if (orders.value.any { it.isOver(now) }) orders.value = orders.value.filter { !it.isOver(now) }
        if (state.value != ConnectionState.Online) return
        val online = computers().filter { it.isOnline }.map { it.id }.toSet()
        for ((order, receiver) in orders.value.next(online, now)) background.launch { deliver(order, receiver) }
    }

    private suspend fun deliver(order: CodeOrder, receiver: String) {
        var gotNothing = true
        try {
            gotNothing = receiver !in wanted || send(receiver, order.code, order.source, order.app) == Delivery.Offline
        } catch (_: CoreFailure) {
            // Nobody waits for a message about it, and the next attempt can work.
        } finally {
            order.answered(receiver, gotNothing, clock.instant())
            tick()
        }
    }

    private suspend fun send(receiver: String, code: String, source: String, app: String): Delivery = try {
        Delivery.of(core.call(request("send_code") {
            put("deviceId", receiver)
            put("code", code)
            put("source", source)
            put("app", app)
        }, CoreLane.Own).text("state"))
    } catch (failure: CoreFailure) {
        if (failure.error.reason !in OFFLINE) throw failure
        Delivery.Offline
    }

    /** The core knows how a code looks. */
    private suspend fun find(text: String): String? = try {
        core.call(request("find_code") { put("text", text) }, CoreLane.Local).text("code")
    } catch (_: CoreFailure) {
        null
    }

    private companion object {
        const val TEST_CODE = "123456"
        val OFFLINE = setOf("offline", "not_authorized")
    }
}
