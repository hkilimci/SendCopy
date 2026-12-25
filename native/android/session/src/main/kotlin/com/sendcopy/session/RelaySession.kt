package com.sendcopy.session

import com.sendcopy.core.NativeCore
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipHistory
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.ConnectionNeed
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.GroupText
import com.sendcopy.domain.JoinRequest
import com.sendcopy.domain.PastTransfer
import com.sendcopy.domain.Peer
import com.sendcopy.domain.PngImage
import com.sendcopy.domain.RelayAddress
import com.sendcopy.domain.SharedContent
import com.sendcopy.domain.TransferJob
import java.io.File
import java.io.IOException
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.util.concurrent.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.put

/** `Reconnecting` means that the core restores a lost connection on its own. */
enum class ConnectionState { Disconnected, Connecting, Online, Reconnecting }

/** [deviceName] is the name of the phone. The user can choose another one for SendCopy. */
class SessionOptions(val dataFolder: File, val deviceName: String)

enum class Appearance { System, Light, Dark }

@Serializable
data class SessionSettings(
    val server: String = "",
    val autoConnect: Boolean = false,
    /** Limits the age of unpinned history. 0 keeps it until the size limit. */
    val keepDays: Int = 30,
    /** Stay connected in the background, so that other devices can always send something. */
    val staysReachable: Boolean = false,
    /** The address that the user typed. It stays while the phone uses the relay of SendCopy. */
    val ownServer: String = "",
    /** Empty uses the name of the phone. */
    val deviceName: String = "",
    val appearance: Appearance = Appearance.System,
    /** Send copied text to the group by itself. */
    val sharesCopies: Boolean = false,
    /** Put received clipboard content on the clipboard of the phone. */
    val copiesReceived: Boolean = true,
    /** Suggestions to save a device that the user does not want to see again. */
    val dismissedContacts: Set<String> = emptySet(),
    /** A known device can send to this phone. The relay has the list, but this must be known also without a connection. */
    val hasKnownSenders: Boolean = false,
    /** Look for a newer version of the app once a day. */
    val checksForUpdates: Boolean = true,
)

/** Text that another device wants to put into the history. */
data class TextOffer(val id: String, val text: String, val senderName: String)

/**
 * The connection to the relay and the group of this device. It owns all other parts of the session.
 *
 * The app has one session, not one for each screen. Every call is made on the main thread, and all
 * state changes happen there, so nothing here needs a lock. Suspending calls finish also when their
 * caller goes away. They throw [CoreFailure], [SessionException] or `IOException` with a message for the user.
 */
class RelaySession private constructor(
    private val options: SessionOptions,
    private val secrets: SecretStore,
    private val core: Core,
    private val files: PhoneFiles,
    private val clock: Clock,
    private val io: CoroutineDispatcher,
    private val scope: CoroutineScope,
    private val stored: Stored,
) {
    /** What [open] read from the disk. */
    private class Stored(
        val vault: Vault, val identity: DeviceIdentity, val settings: SessionSettings, val store: HistoryStore,
        val history: ClipHistory, val jobs: List<TransferJob>, val recent: List<PastTransfer>, val isGroupMember: Boolean,
    )

    private val background = Background(scope)
    private val settingsState = MutableStateFlow(stored.settings)
    private val settingsWriter = StateWriter(settingsState, io) { stored.vault.saveJson(SETTINGS, it) }
    private val connectionState = MutableStateFlow(ConnectionState.Disconnected)
    private val code = MutableStateFlow<String?>(null)
    private val joinCode = MutableStateFlow<String?>(null)
    private val requestList = MutableStateFlow(emptyList<JoinRequest>())
    private val peerList = MutableStateFlow(emptyList<Peer>())
    private val incomingText = MutableStateFlow<TextOffer?>(null)
    private val needState = MutableStateFlow(ConnectionNeed(isAppVisible = false, work = emptySet()))

    private val wantedRelay = MutableStateFlow(stored.settings.server.takeIf { stored.settings.autoConnect && it.isNotEmpty() })
    private var wanted by wantedRelay::value
    /** Known also without a connection. */
    private var isGroupMember = stored.isGroupMember
    private var isAppVisible = false
    private var offlineSince: Instant? = clock.instant()
    private var unneededSince: Instant? = null
    private var nextConnect = Instant.MIN
    private var nextExpiry = Instant.MIN
    private var nextJoinCheck = Instant.MIN
    /** Until then a hidden phone stays connected for the answer of the group. */
    private var joinPatienceEnd = Instant.MIN
    private var nextRequestCheck = Instant.MIN
    private val groupText = GroupText()
    /** Copied text that no device of the group could receive yet. */
    private var copiedText: String? = null
    private var copiedTextEnd = Instant.MIN
    /** Changes with each connection, so that the event loop of an old one stops. */
    private var connection = 0
    /** The name that the relay got from this connection. */
    private var announcedName = ""
    private var isBusy = false
    private var connectProblem: String? = null

    val history = HistoryLibrary(stored.store, stored.history, files, clock, io, background)
    private val received = ReceivedClips(settingsState, groupText)
    val transfers = TransferManager(core, stored.vault, history, files, clock, io, background, received, stored.jobs, stored.recent)
    val codes = OneTimeCodes(core, history, transfers, clock, background, received)
    val known = KnownDevices(core, background) { devices ->
        val hasSenders = devices.any { it.rule != DeviceRule.OneTimeCode }
        if (hasSenders != settingsState.value.hasKnownSenders) applySettings { it.copy(hasKnownSenders = hasSenders) }
    }

    /** Messages for the user about what happened in the background. */
    val traffic = RelayTraffic(core, background)
    val notices: SharedFlow<String> = background.notices
    val settings: StateFlow<SessionSettings> = settingsState.asStateFlow()
    val state: StateFlow<ConnectionState> = connectionState.asStateFlow()
    /** The relay that this device belongs to, also while it is offline. Null after the user disconnects. */
    val relay: StateFlow<String?> = wantedRelay.asStateFlow()
    /** The foreground service runs while this needs it. */
    val need: StateFlow<ConnectionNeed> = needState.asStateFlow()
    /** Null when this device is not in a group or not connected. */
    val pairingCode: StateFlow<String?> = code.asStateFlow()
    /** The pairing code of the group that this phone asked to join. */
    val joining: StateFlow<String?> = joinCode.asStateFlow()
    /** Devices that want to join the group of this phone. */
    val joinRequests: StateFlow<List<JoinRequest>> = requestList.asStateFlow()
    /** Received content that belongs on the clipboard of the phone now. It is already in the history. */
    val toCopy: SharedFlow<ClipEntry> = received.toCopy
    /** The other devices of the group. */
    val peers: StateFlow<List<Peer>> = peerList.asStateFlow()
    val textOffer: StateFlow<TextOffer?> = incomingText.asStateFlow()
    private var textOfferEnd = Instant.MAX
    /** What the other devices call this phone. */
    val deviceName get() = settingsState.value.deviceName.ifEmpty { options.deviceName }

    /** The app calls this when its first screen appears and when its last one disappears. */
    fun setAppVisible(isVisible: Boolean) {
        isAppVisible = isVisible
        // The user looks at the app now, so do not wait for the next attempt.
        if (isVisible) {
            nextConnect = Instant.MIN
            history.readPicturesAgain()
        }
        tick()
    }

    /** The app calls this twice a second while it is visible or its service runs. */
    fun tick() {
        val now = clock.instant()
        if (now >= nextExpiry) expireHistory()
        if (now >= textOfferEnd) incomingText.value = null
        updateNeed(now)
        if (shouldConnect(now) || shouldRest(now)) background.launch {
            // An action of the user can come first.
            val server = wanted
            if (server != null && shouldConnect(now)) retryConnect(server)
            else if (shouldRest(now)) exclusive { detach() }
        }
        if (connectionState.value == ConnectionState.Online) {
            codes.tick()
            // The relay also announces both, but an announcement can get lost.
            if (joinCode.value != null && now >= nextJoinCheck) background.launch { checkJoin() }
            if (code.value != null && now >= nextRequestCheck) background.launch { refreshJoinRequests() }
        }
        transfers.tick()
    }

    suspend fun changeSettings(change: (SessionSettings) -> SessionSettings) = background.complete { applySettings(change) }

    /** Connects to a relay and returns to the group of this device there. If it fails, [tick] tries again until [disconnect]. */
    suspend fun connect(server: String) = background.complete { exclusive { attach(server) } }

    /** Also ends an attempt to connect, because that can take long while the relay does not answer. */
    suspend fun disconnect() = background.complete { if (connectionState.value == ConnectionState.Connecting) end() else exclusive(::end) }

    private suspend fun end() {
        wanted = null
        joinCode.value = null
        transfers.consent.withdraw()
        detach()
        applySettings { it.copy(autoConnect = false) }
    }

    /** An empty name returns to the name of the phone. */
    suspend fun rename(input: String) = background.complete {
        val typed = input.trim().take(MAX_NAME)
        val name = typed.ifEmpty { options.deviceName }
        if (connectionState.value == ConnectionState.Online) announce(name)
        applySettings { it.copy(deviceName = typed) }
    }

    /** The core signs in again with the name that it knows, so a name that the user changed meanwhile has to follow. */
    private suspend fun announce(name: String) {
        if (name == announcedName) return
        core.call(request("update_device_info") {
            put("deviceName", name)
            put("platform", "android")
        })
        announcedName = name
    }

    /** Creates a group with a new pairing code. Each device that enters the code needs the yes of a member. */
    suspend fun createGroup() = background.complete {
        exclusive {
            requireGroup(false)
            val created = core.call(request("generate_pairing_code") { put("approval", true) })
            pair(created.text("pairingCode") ?: throw SessionException("The relay sent no pairing code."))
        }
    }

    /** Returns false when a member of the group must accept this phone first. [joining] then has the code, and the phone joins by itself. */
    suspend fun joinGroup(pairingCode: String): Boolean = background.complete {
        var isMember = false
        exclusive {
            requireGroup(false)
            val typed = pairingCode.trim().lowercase()
            try {
                pair(typed)
                isMember = true
            } catch (failure: CoreFailure) {
                if (failure.error.reason != APPROVAL_REQUIRED) throw failure
                nextJoinCheck = clock.instant() + JOIN_PAUSE
                waitForApproval(typed)
            }
        }
        isMember
    }

    /** Withdraws the request of [joinGroup]. */
    suspend fun cancelJoin() = background.complete {
        waitForApproval(null)
        core.call(request("cancel_join"))
    }

    /** The answer can take a while, so the request also survives the end of the app. */
    private suspend fun waitForApproval(pairingCode: String?) {
        val secret = joinSecret(wanted ?: return)
        joinCode.value = pairingCode
        joinPatienceEnd = clock.instant() + JOIN_PATIENCE
        withContext(io) { if (pairingCode == null) secrets.remove(secret) else secrets.write(secret, pairingCode.encodeToByteArray()) }
    }

    /** Any member can answer. */
    suspend fun answerJoin(request: JoinRequest, accept: Boolean) = background.complete {
        try {
            core.call(request("answer_join") {
                put("deviceId", request.deviceId)
                put("accept", accept)
            })
            requestList.update { requests -> requests.filter { it.deviceId != request.deviceId } }
        } finally {
            background.launch { refreshJoinRequests() }
        }
    }

    suspend fun leaveGroup() = background.complete {
        exclusive {
            requireGroup(true)
            core.call(request("leave_group"))
            forgetGroup()
        }
    }

    suspend fun removeDevice(peer: Peer) = background.complete {
        exclusive {
            requireGroup(true)
            core.call(request("remove_device") { put("deviceId", peer.id) })
            peerList.update { peers -> peers.filter { it.id != peer.id } }
        }
    }

    /** Answers [textOffer]. Accepted text arrives in the history. */
    suspend fun answerText(accept: Boolean) = background.complete {
        val offer = incomingText.value
        if (offer != null) {
            // It is also over when the answer fails, because then the relay has already dropped it.
            incomingText.value = null
            core.call(request(if (accept) "clipboard_accept" else "clipboard_reject") { put("offerId", offer.id) })
        }
    }

    /** Sends what another app shared. Its text and images also enter the history. */
    suspend fun send(content: SharedContent, peer: Peer) = background.complete {
        transfers.send(content.outgoing(deviceName, clock.instant()), peer)
        background.launch { keep(content) }
    }

    /** The same for a device that is not in the group. */
    suspend fun shareByCode(content: SharedContent) = background.complete {
        codes.share(content.outgoing(deviceName, clock.instant()))
        background.launch { keep(content) }
    }

    /** Puts text and images into the history, and returns how many items it added. */
    suspend fun remember(content: SharedContent): Int = background.complete { keep(content).also { if (it > 0) shareCopy(content) } }

    /** Saves everything and closes the connection. Transfers continue after the next start. */
    suspend fun close() {
        wanted = null
        connection++
        transfers.offline()
        try {
            background.complete {
                for (save in listOf(history::flush, transfers::flush, settingsWriter::flush)) {
                    try {
                        save()
                    } catch (_: IOException) {
                        // Nobody is left to read a message, and the other parts can still be saved.
                    }
                }
            }
        } finally {
            core.close()
            scope.cancel()
        }
    }

    private suspend fun attach(server: String) {
        val address = RelayAddress.normalize(server) ?: throw SessionException("Enter a relay address with https://.")
        wanted = address
        detach()
        connectionState.value = ConnectionState.Connecting
        val current = connection
        // The core finishes an attempt even when the user disconnects meanwhile.
        fun mustContinue() {
            if (current != connection) throw SessionException("The connection was interrupted.")
        }
        try {
            val name = deviceName
            core.connect(RelayAddress.toConnect(address), stored.identity, name)
            announcedName = name
            mustContinue()
            val saved = withContext(io) { secrets.read(groupSecret(address)) }
            val asked = if (saved == null) withContext(io) { secrets.read(joinSecret(address)) }?.decodeToString() else null
            mustContinue()
            isGroupMember = saved != null
            if (asked != joinCode.value) {
                joinCode.value = asked
                joinPatienceEnd = clock.instant() + JOIN_PATIENCE
            }
            // Without this step the device would look connected but miss its group.
            if (saved != null) reattach(saved.decodeToString())
            mustContinue()
        } catch (error: Exception) {
            nextConnect = clock.instant() + CONNECT_PAUSE
            detach()
            throw error
        }
        connectProblem = null
        setState(ConnectionState.Online)
        settingsState.update { it.copy(server = address, autoConnect = true, ownServer = if (address == RelayAddress.SENDCOPY) it.ownServer else address) }
        background.launch(SETTINGS_PROBLEM) { settingsWriter.save() }
        background.launch { listen(current) }
        refresh()
    }

    /** Reports a problem once, not at each attempt. */
    private suspend fun retryConnect(server: String) {
        try {
            exclusive { attach(server) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            // The user ended the attempt, or already knows the problem.
            if (wanted == null || error.text == connectProblem) return
            connectProblem = error.text
            throw error
        }
    }

    private suspend fun detach() {
        connection++
        codes.cancel()
        loseGroupState()
        goOffline(ConnectionState.Disconnected)
        // On its own thread, because the command thread may wait for the relay.
        core.call(request("disconnect"), CoreLane.Own)
    }

    /** Waits for relay events. The core reconnects while this waits. */
    private suspend fun listen(current: Int) {
        while (current == connection) {
            try {
                val event = core.call(request("next_event") { put("timeoutMs", 25_000) }, CoreLane.Events)
                if (current == connection) handle(event.text("name").orEmpty(), (event as JsonObject)["data"] ?: JsonNull)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: CoreFailure) {
                if (failure.error.code == "timeout") continue
                if (current != connection) return
                goOffline(ConnectionState.Reconnecting)
                delay(LISTEN_PAUSE.toMillis())
            } catch (error: Exception) {
                background.notify(error.text)
            }
        }
    }

    private suspend fun handle(name: String, data: JsonElement) {
        when (name) {
            "core-offline" -> goOffline(ConnectionState.Reconnecting)
            "core-resync" -> {
                setState(ConnectionState.Online)
                val group = code.value
                if (data.text("membership") == "lost") loseGroup()
                // Events got lost. The relay sends the device list again after this.
                else if (data.text("cause") == "overflow" && group != null) background.launch { recover(group) }
                refresh()
            }
            "transfer-v2-offers" -> background.launch { transfers.refreshOffers() }
            "devices-updated" -> {
                peerList.value = ((data as? JsonObject)?.get("devices") as? JsonArray).orEmpty().mapNotNull(::parsePeer).filter { it.id != stored.identity.id }
                background.launch { sendCopiedText() }
            }
            "join-requests-changed" -> background.launch { refreshJoinRequests() }
            "join-answered" -> background.launch { checkJoin() }
            "known-devices-changed" -> background.launch { known.refresh() }
            "relay-usage-warning" -> traffic.warn(data)
            "device-removed" -> {
                // The message can be about a group that this device already left.
                val group = code.value ?: return
                if (data.text("pairingCode").let { it != null && it != group }) return
                loseGroup()
                background.launch { transfers.refreshOffers() }
            }
            "clipboard-update" -> {
                val text = data.text("text")
                if (text.isNullOrEmpty()) return
                val sender = senderName(data)
                val entry = ClipEntry.content(listOf(ClipPart.text(text)), sender, clock.instant())
                history.add(entry)
                received.accept(entry)
                background.notify("Received text from $sender. ${received.hint}")
            }
            "clipboard-incoming" -> data.text("clipboardTransferId")?.let {
                textOfferEnd = clock.instant() + TEXT_OFFER_TIME
                incomingText.value = TextOffer(it, data.text("text").orEmpty(), senderName(data))
            }
            "one-time-file-ready-to-send" -> background.launch { codes.claimed(data) }
        }
    }

    /** Events are only hints, so everything the relay knows is read again after a gap. */
    private fun refresh() {
        transfers.online(wanted ?: return)
        nextJoinCheck = Instant.MIN
        nextRequestCheck = Instant.MIN
        background.launch { announce(deviceName) }
        background.launch { codes.check() }
        background.launch { known.refresh() }
    }

    private fun goOffline(state: ConnectionState) {
        transfers.offline()
        known.offline()
        traffic.offline()
        peerList.value = emptyList()
        requestList.value = emptyList()
        incomingText.value = null
        setState(state)
    }

    private fun setState(state: ConnectionState) {
        offlineSince = if (state == ConnectionState.Online) null else offlineSince ?: clock.instant()
        connectionState.value = state
    }

    private suspend fun pair(pairingCode: String) {
        val secret = groupSecret(wanted!!)
        core.call(request("pair") { put("pairingCode", pairingCode) })
        withContext(io) { secrets.write(secret, pairingCode.encodeToByteArray()) }
        code.value = pairingCode
        isGroupMember = true
        if (joinCode.value != null) waitForApproval(null)
    }

    /** Joins when a member accepted this phone. */
    private suspend fun checkJoin() {
        val wantedCode = joinCode.value ?: return
        val current = connection
        nextJoinCheck = clock.instant() + JOIN_PAUSE
        val state = try {
            core.call(request("join_state") { put("pairingCode", wantedCode) }).text("state")
        } catch (_: CoreFailure) {
            // The next check asks again.
            return
        }
        if (joinCode.value != wantedCode || current != connection) return
        when (state) {
            // Another action can run now. The next check then joins.
            "approved" -> if (isBusy) nextJoinCheck = Instant.MIN else {
                try {
                    exclusive { pair(wantedCode) }
                } catch (failure: CoreFailure) {
                    // For example, the group is full now. Another attempt would get the same answer.
                    if (failure.error.reason == REJECTED) background.launch { cancelJoin() }
                    throw failure
                }
                background.notify("This phone joined the group.")
            }
            "none" -> {
                waitForApproval(null)
                background.notify("The group did not accept this phone, or the request is too old. You can ask again.")
            }
        }
    }

    private suspend fun refreshJoinRequests() {
        val group = code.value ?: return
        nextRequestCheck = clock.instant() + REQUEST_PAUSE
        val list = try {
            core.call(request("join_requests"))
        } catch (_: CoreFailure) {
            return
        }
        if (code.value == group && connectionState.value == ConnectionState.Online) requestList.value = (list as? JsonArray).orEmpty().mapNotNull(::parseRequest)
    }

    /** Sends copied text to the group when the user wants that. The phone may still be connecting. */
    private fun shareCopy(content: SharedContent) {
        if (!settingsState.value.sharesCopies || content.isSensitive || content.files.isNotEmpty()) return
        // An unsent text can come again, and otherwise this one takes its place.
        copiedText?.let(groupText::failed)
        copiedText = null
        copiedText = groupText.next(content.text) ?: return
        copiedTextEnd = clock.instant() + COPY_PATIENCE
        background.launch { sendCopiedText() }
    }

    private suspend fun sendCopiedText() {
        val text = copiedText ?: return
        if (clock.instant() >= copiedTextEnd || !settingsState.value.sharesCopies) {
            copiedText = null
            groupText.failed(text)
        } else if (connectionState.value == ConnectionState.Online && code.value != null && peerList.value.any { it.isOnline }) {
            copiedText = null
            try {
                core.call(request("send_text_to_group") { put("text", text) })
            } catch (failure: CoreFailure) {
                groupText.failed(text)
                throw failure
            }
            background.notify("Copied text sent to your group.")
        }
    }

    private suspend fun reattach(pairingCode: String) {
        try {
            core.call(request("reattach") { put("pairingCode", pairingCode) })
            code.value = pairingCode
        } catch (failure: CoreFailure) {
            if (failure.error.reason != "membership_unavailable") throw failure
            loseGroup()
        }
    }

    /** Without an answer the device list could stay wrong, so [tick] connects again. */
    private suspend fun recover(pairingCode: String) {
        val current = connection
        try {
            reattach(pairingCode)
        } catch (_: CoreFailure) {
            if (current == connection) detach()
        }
    }

    private suspend fun loseGroup() {
        forgetGroup()
        background.notify("This phone is no longer in the group. Enter the pairing code to ask to join again.")
    }

    private suspend fun forgetGroup() {
        isGroupMember = false
        loseGroupState()
        wanted?.let { server -> withContext(io) { secrets.remove(groupSecret(server)) } }
    }

    private fun loseGroupState() {
        code.value = null
        peerList.value = emptyList()
        requestList.value = emptyList()
    }

    private fun shouldConnect(now: Instant) =
        !isBusy && wanted != null && needState.value.isConnectionNeeded && connectionState.value == ConnectionState.Disconnected && now >= nextConnect

    /** Nobody needs the connection, so the phone can save its battery. */
    private fun shouldRest(now: Instant) =
        !isBusy && connectionState.value != ConnectionState.Disconnected && unneededSince?.let { now >= it + IDLE_PAUSE } == true

    private fun updateNeed(now: Instant) {
        val need = ConnectionNeed.of(
            now, isAppVisible, settingsState.value.staysReachable, isGroupMember || settingsState.value.hasKnownSenders,
            joinCode.value != null && now < joinPatienceEnd, transfers.isPreparing.value, transfers.jobs.value.filter { it.server == wanted },
            transfers.offers.value, incomingText.value != null, codes.share.value, transfers.consent, offlineSince,
        )
        // Without a relay there is nothing to stay connected to.
        needState.value = if (wanted == null) need.copy(work = emptySet()) else need
        unneededSince = if (needState.value.isConnectionNeeded) null else unneededSince ?: now
    }

    /** The history keeps the text and a PNG copy of each image that is not too large. */
    private suspend fun keep(content: SharedContent): Int {
        var added = 0
        // One after another, because the pictures of a large share do not fit into the memory together.
        for (file in content.files.filter { it.belongsInHistory }) {
            val png = withContext(io) { files.toPng(file.uri) }?.takeIf { it.size <= MAX_PART_BYTES && PngImage.isSafe(it) } ?: continue
            if (history.add(ClipEntry.content(listOf(ClipPart(ClipFormat.Png, png)), deviceName, clock.instant()))) added++
        }
        content.textEntry(deviceName, clock.instant())?.let { if (history.add(it)) added++ }
        return added
    }

    private suspend fun applySettings(change: (SessionSettings) -> SessionSettings) {
        settingsState.update(change)
        expireHistory()
        settingsWriter.save()
    }

    private fun expireHistory() {
        nextExpiry = clock.instant() + EXPIRY_PAUSE
        val days = settingsState.value.keepDays
        if (days > 0) history.removeOlderThan(Duration.ofDays(days.toLong()))
    }

    private fun requireGroup(isMember: Boolean) {
        if (connectionState.value != ConnectionState.Online) throw SessionException("SendCopy is not connected.")
        if ((code.value != null) != isMember) throw SessionException(if (isMember) "This phone is not in a group." else "Leave the current group first.")
    }

    /** Actions that change the connection or the group do not overlap. */
    private suspend fun exclusive(action: suspend () -> Unit) {
        if (isBusy) throw SessionException("Wait until the current action is finished.")
        isBusy = true
        try {
            action()
        } finally {
            isBusy = false
        }
    }

    companion object {
        private const val SETTINGS = "settings"
        private const val SETTINGS_PROBLEM = "The settings could not be saved: "
        /** Limit of one format in a clipboard bundle. */
        private const val MAX_PART_BYTES = 16 * 1024 * 1024
        private val CONNECT_PAUSE: Duration = Duration.ofSeconds(10)
        private val LISTEN_PAUSE: Duration = Duration.ofSeconds(3)
        private val EXPIRY_PAUSE: Duration = Duration.ofMinutes(10)
        /** The user often leaves the app only for a moment, for example to copy something. */
        private val IDLE_PAUSE: Duration = Duration.ofSeconds(30)
        /** The relay drops a text offer that nobody answers after this time. */
        private val TEXT_OFFER_TIME: Duration = Duration.ofMinutes(2)
        /** The relay refuses for good. Other reasons can pass, for example a failure of its storage. */
        private const val REJECTED = "rejected"
        private const val APPROVAL_REQUIRED = "approval_required"
        private val JOIN_PAUSE: Duration = Duration.ofSeconds(30)
        /** The user probably accepts this phone soon. A longer connection would cost battery. */
        private val JOIN_PATIENCE: Duration = Duration.ofMinutes(10)
        private val REQUEST_PAUSE: Duration = Duration.ofMinutes(1)
        /** An older text would surprise the user on the other devices. */
        private val COPY_PATIENCE: Duration = Duration.ofMinutes(1)
        private const val MAX_NAME = 60

        /**
         * Reads the saved data on [io] and creates the session.
         * @param scope runs on the main thread and lives as long as the process.
         */
        suspend fun open(
            options: SessionOptions,
            secrets: SecretStore,
            files: PhoneFiles,
            scope: CoroutineScope,
            core: Core = CoreClient(),
            clock: Clock = Clock.systemUTC(),
            io: CoroutineDispatcher = Dispatchers.IO,
            generateSeed: () -> ByteArray = NativeCore::generateSeed,
        ): RelaySession {
            val stored = withContext(io) {
                val vault = Vault.open(options.dataFolder, secrets)
                val identity = DeviceIdentity.loadOrCreate(secrets, generateSeed)
                val settings = vault.loadJson<SessionSettings>(SETTINGS) ?: SessionSettings()
                val jobs = vault.loadJson<List<TransferJob>>(TransferManager.STORE).orEmpty()
                // Nothing depends on this list, so a damaged one only starts again.
                val recent = runCatching { vault.loadJson<List<PastTransfer>>(TransferManager.RECENT) }.getOrNull().orEmpty()
                vault.removeUnusedWorkFolders(jobs.map { it.path })
                val store = HistoryStore(vault)
                Stored(vault, identity, settings, store, store.load(), jobs, recent, secrets.read(groupSecret(settings.server)) != null)
            }
            val sessionScope = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext[Job]))
            return RelaySession(options, secrets, core, files, clock, io, sessionScope, stored)
        }

        private fun groupSecret(server: String) = "pairing:$server"
        private fun joinSecret(server: String) = "joining:$server"

        private fun senderName(data: JsonElement) = (data as? JsonObject)?.get("from")?.text("deviceName")?.ifEmpty { null } ?: "another device"

        private fun parseRequest(device: JsonElement): JoinRequest? =
            JoinRequest(device.text("deviceId") ?: return null, device.text("deviceName") ?: "Device", device.text("platform").orEmpty())

        private fun parsePeer(device: JsonElement): Peer? = Peer(
            id = device.text("deviceId") ?: return null,
            name = device.text("deviceName") ?: "Device",
            platform = device.text("platform").orEmpty(),
            isOnline = ((device as JsonObject)["isConnected"] as? JsonPrimitive)?.booleanOrNull == true,
        )
    }
}
