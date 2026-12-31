package com.sendcopy.session

import com.sendcopy.core.NativeCore
import com.sendcopy.domain.BackgroundWork
import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipHistory
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.ConnectionNeed
import com.sendcopy.domain.Delivery
import com.sendcopy.domain.GroupText
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.domain.MeetingRole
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
    /** Another device can send to this phone. Only a connected core knows the devices, but this must be known before. */
    val hasSenders: Boolean = false,
    /** Send the verification codes of messages to [codeReceivers]. */
    val sendsCodes: Boolean = false,
    /** IDs of computers in the group. */
    val codeReceivers: Set<String> = emptySet(),
    /** Look for a newer version of the app once a day. */
    val checksForUpdates: Boolean = true,
)

/** Text that another device wants to put into the history. It waits until the connection ends. */
data class TextOffer(val id: String, val text: String, val senderName: String)

/**
 * The connection to the relay. It owns all other parts of the session.
 *
 * The app has one session, not one for each screen. Every call is made on the main thread, and all
 * state changes happen there, so nothing here needs a lock. Suspending calls finish also when their
 * caller goes away. They throw [CoreFailure], [SessionException] or `IOException` with a message for the user.
 */
class RelaySession private constructor(
    private val options: SessionOptions,
    private val core: Core,
    private val files: PhoneFiles,
    private val clock: Clock,
    private val io: CoroutineDispatcher,
    private val scope: CoroutineScope,
    private val stored: Stored,
) {
    /** What [open] read from the disk. */
    private class Stored(
        val vault: Vault, val seed: ByteArray, val settings: SessionSettings, val store: HistoryStore,
        val history: ClipHistory, val jobs: List<TransferJob>, val recent: List<PastTransfer>, val closing: List<ClosedTransfer>,
    )

    private val background = Background(scope)
    private val settingsState = MutableStateFlow(stored.settings)
    private val settingsWriter = StateWriter(settingsState, io) { stored.vault.saveJson(SETTINGS, it) }
    private val connectionState = MutableStateFlow(ConnectionState.Disconnected)
    private val damagedState = MutableStateFlow(false)
    private val incomingTexts = MutableStateFlow(emptyList<TextOffer>())
    private val needState = MutableStateFlow(ConnectionNeed(isAppVisible = false, work = emptySet()))

    private val wantedRelay = MutableStateFlow(stored.settings.server.takeIf { stored.settings.autoConnect && it.isNotEmpty() })
    private var wanted by wantedRelay::value
    private var isAppVisible = false
    private var offlineSince: Instant? = clock.instant()
    private var unneededSince: Instant? = null
    private var nextConnect = Instant.MIN
    private var nextExpiry = Instant.MIN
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
    val transfers = TransferManager(core, stored.vault, history, files, clock, io, background, received, stored.jobs, stored.recent, stored.closing)
    val devices: Devices = Devices(core, background) { list ->
        meetings.follow(list.group)
        val members = list.group?.members.orEmpty().map { it.id }.toSet()
        // A computer that left the group gets no codes, also after it came back.
        val change = { it: SessionSettings -> it.copy(hasSenders = list.hasSenders, codeReceivers = it.codeReceivers.intersect(members)) }
        if (change(settingsState.value) != settingsState.value) applySettings(change)
        background.launch { sendCopiedText() }
    }
    val meetings: Meetings = Meetings(core, clock, background, ::meetingOver)
    val codes: OneTimeCodes = OneTimeCodes(core, transfers, meetings, clock, background)
    val traffic = RelayTraffic(core, background)
    /** Messages for the user about what happened in the background. */
    val notices: SharedFlow<String> = background.notices
    val settings: StateFlow<SessionSettings> = settingsState.asStateFlow()
    val state: StateFlow<ConnectionState> = connectionState.asStateFlow()
    /** The relay that this device belongs to, also while it is offline. Null after the user disconnects. */
    val relay: StateFlow<String?> = wantedRelay.asStateFlow()
    /** The foreground service runs while this needs it. */
    val need: StateFlow<ConnectionNeed> = needState.asStateFlow()
    /** The core cannot read the keys of this device. Only [startAgain] or [disconnect] goes on. */
    val isDamaged: StateFlow<Boolean> = damagedState.asStateFlow()
    /** Received content that belongs on the clipboard of the phone now. It is already in the history. */
    val toCopy: SharedFlow<ClipEntry> = received.toCopy
    /** Texts that wait for an answer, the oldest first. */
    val textOffers: StateFlow<List<TextOffer>> = incomingTexts.asStateFlow()
    private var textPatienceEnd = Instant.MIN
    val autoSend = AutoSend(core, settings, devices.list, relay, state, clock, background) {
        nextConnect = Instant.MIN
        tick()
    }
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
        updateNeed(now)
        if (shouldConnect(now) || shouldRest(now)) background.launch {
            // An action of the user can come first.
            val server = wanted
            if (server != null && shouldConnect(now)) retryConnect(server)
            else if (shouldRest(now)) exclusive { detach() }
        }
        if (connectionState.value == ConnectionState.Online) meetings.tick()
        // The time of a code also ends without a connection.
        codes.tick()
        transfers.tick()
        autoSend.tick()
    }

    suspend fun changeSettings(change: (SessionSettings) -> SessionSettings) = background.complete { applySettings(change) }

    /** Connects to a relay. If it fails, [tick] tries again until [disconnect]. */
    suspend fun connect(server: String) = background.complete { exclusive { attach(server) } }

    /** Begins as a new device after [isDamaged]. Its group and its saved devices are lost. */
    suspend fun startAgain() = background.complete { exclusive { attach(wanted ?: return@exclusive, reset = true) } }

    /** Also ends an attempt to connect, because that can take long while the relay does not answer. */
    suspend fun disconnect() = background.complete { if (connectionState.value == ConnectionState.Connecting) end() else exclusive(::end) }

    private suspend fun end() {
        wanted = null
        damagedState.value = false
        transfers.withdrawConsent()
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
        core.call(request("rename") {
            put("deviceName", name)
            put("platform", "android")
        })
        announcedName = name
    }

    /** Accepted text arrives in the history. */
    suspend fun answerText(offer: TextOffer, accept: Boolean) = background.complete {
        if (offer in incomingTexts.value) {
            // It is also over when the answer fails, because then the core does not have it any more.
            incomingTexts.update { it - offer }
            val answer = core.call(request("answer_text") {
                put("messageId", offer.id)
                put("accept", accept)
            }, CoreLane.Own)
            answer.text("text")?.let { receive(it, offer.senderName) }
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

    private suspend fun attach(server: String, reset: Boolean = false) {
        val address = RelayAddress.normalize(server) ?: throw SessionException("Enter a relay address with https://.")
        wanted = address
        damagedState.value = false
        detach()
        connectionState.value = ConnectionState.Connecting
        val current = connection
        try {
            val name = deviceName
            core.connect(CoreSettings(address, File(options.dataFolder, CORE_FOLDER), name, reset), stored.seed)
            announcedName = name
            // The core finishes an attempt even when the user disconnects meanwhile.
            if (current != connection) throw SessionException("The connection was interrupted.")
        } catch (error: Exception) {
            nextConnect = clock.instant() + CONNECT_PAUSE
            if (current == connection && (error as? CoreFailure)?.error?.reason == STATE_DAMAGED) damagedState.value = true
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
            // The user ended the attempt, has to answer a question, or already knows the problem.
            if (wanted == null || damagedState.value || error.text == connectProblem) return
            connectProblem = error.text
            throw error
        }
    }

    private suspend fun detach() {
        connection++
        codes.end()
        meetings.end()
        incomingTexts.value = emptyList()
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

    /** One event after another, so that a later one never comes first. Nothing here may wait for the relay. */
    private suspend fun handle(name: String, data: JsonElement) {
        when (name) {
            "core-offline" -> {
                goOffline(ConnectionState.Reconnecting)
                // The core still knows the group, and the user can forget it now.
                devices.refresh()
            }
            "core-resync" -> {
                setState(ConnectionState.Online)
                refresh()
            }
            "devices-changed" -> devices.refresh()
            "offers-changed" -> background.launch { transfers.refreshOffers() }
            "requests-changed" -> meetings.refreshRequests()
            "meeting" -> meetings.follow(data)
            "member-added" -> devices.welcome(data)
            "removed-from-group" -> {
                background.notify(data.text("by")?.let { "$it removed this phone from the group." } ?: "This phone is no longer in the group.")
                devices.refresh()
            }
            "relay-usage-warning" -> traffic.warn(data)
            "text" -> data.text("text")?.let { receive(it, senderName(data)) }
            "text-waiting" -> {
                val offer = TextOffer(data.text("messageId") ?: return, data.text("text").orEmpty(), senderName(data))
                textPatienceEnd = clock.instant() + TEXT_PATIENCE
                // The core keeps as many.
                incomingTexts.update { (it + offer).takeLast(MAX_TEXTS) }
            }
            "text-answered" -> if (data.flag("accepted") == false) Delivery.Declined.problem(senderName(data))?.let(background::notify)
        }
    }

    private fun receive(text: String, sender: String) {
        if (text.isEmpty()) return
        val entry = ClipEntry.content(listOf(ClipPart.text(text)), sender, clock.instant())
        history.add(entry)
        received.accept(entry)
        background.notify("Received text from $sender. ${received.hint}")
    }

    private suspend fun meetingOver(end: MeetingEnd) {
        val peer = end.peer
        if (peer != null && end.purpose == MeetingPurpose.Transfer) {
            // A new code brings back a suggestion that the user has dismissed.
            if (peer.id in settingsState.value.dismissedContacts) applySettings { it.copy(dismissedContacts = it.dismissedContacts - peer.id) }
        }
        if (peer != null && end.role == MeetingRole.Guest) {
            if (end.purpose == MeetingPurpose.Transfer) transfers.expect(peer.id)
            background.notify(if (end.purpose == MeetingPurpose.Transfer) "Connected to ${peer.name}. The content arrives now." else "This phone is now in a group with ${peer.name}.")
        }
        codes.over(end)
    }

    /** Events are only hints, so everything is read again after a gap. */
    private suspend fun refresh() {
        transfers.online(wanted ?: return)
        devices.refresh()
        meetings.refresh()
        traffic.refresh()
        background.launch { announce(deviceName) }
        autoSend.tick()
    }

    private fun goOffline(state: ConnectionState) {
        transfers.offline()
        devices.offline()
        meetings.offline()
        traffic.offline()
        setState(state)
    }

    private fun setState(state: ConnectionState) {
        offlineSince = if (state == ConnectionState.Online) null else offlineSince ?: clock.instant()
        connectionState.value = state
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
        } else if (connectionState.value == ConnectionState.Online && devices.list.value.group?.isStopped == false && devices.members.any { it.isOnline }) {
            copiedText = null
            val names = devices.members.associate { it.id to it.name }
            val answers = try {
                (core.call(request("send_text_to_group") { put("text", text) }, CoreLane.Own) as? JsonArray).orEmpty()
            } catch (failure: CoreFailure) {
                groupText.failed(text)
                throw failure
            }
            val states = answers.map { (names[it.text("deviceId")] ?: "Another device") to Delivery.of(it.text("state")) }
            if (states.all { it.second == Delivery.Offline }) return groupText.failed(text)
            // A device that is offline is no problem, because it is not at hand.
            val problems = states.filter { it.second != Delivery.Offline }.mapNotNull { (name, state) -> state.problem(name) }
            background.notify(problems.joinToString(" ").ifEmpty { "Copied text sent to your group." })
        }
    }

    private fun shouldConnect(now: Instant) =
        !isBusy && wanted != null && !damagedState.value && needState.value.isConnectionNeeded && connectionState.value == ConnectionState.Disconnected && now >= nextConnect

    /** Nobody needs the connection, so the phone can save its battery. */
    private fun shouldRest(now: Instant) =
        !isBusy && connectionState.value != ConnectionState.Disconnected && unneededSince?.let { now >= it + IDLE_PAUSE } == true

    private fun updateNeed(now: Instant) {
        val need = ConnectionNeed.of(
            now, isAppVisible, settingsState.value.staysReachable, settingsState.value.hasSenders,
            meetings.current.value, transfers.isPreparing.value, transfers.jobs.value.filter { it.server == wanted },
            transfers.offers.value, incomingTexts.value.isNotEmpty() && now < textPatienceEnd, codes.share.value, transfers.awaitsContent, autoSend.isSending, offlineSince,
        )
        val before = needState.value
        // Without a relay there is nothing to stay connected to, and without keys nothing works.
        needState.value = if (wanted == null || damagedState.value) need.copy(work = emptySet()) else need
        unneededSince = when {
            needState.value.isConnectionNeeded -> null
            // Nobody returns after a verification code. Android can block this connection soon, and the next code would get lost in it.
            before == ConnectionNeed(isAppVisible = false, setOf(BackgroundWork.AutoSend)) -> now - IDLE_PAUSE
            else -> unneededSince ?: now
        }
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
        val before = settingsState.value
        val after = change(before)
        settingsState.value = after
        try {
            settingsWriter.save()
        } catch (error: IOException) {
            // A switch must not show what the next start does not know.
            settingsState.compareAndSet(after, before)
            throw error
        }
        expireHistory()
    }

    private fun expireHistory() {
        nextExpiry = clock.instant() + EXPIRY_PAUSE
        val days = settingsState.value.keepDays
        if (days > 0) history.removeOlderThan(Duration.ofDays(days.toLong()))
    }

    /** Actions that change the connection do not overlap. */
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
        /** The core forgets the waiting texts when it disconnects, so a hidden phone stays connected for them. */
        private val TEXT_PATIENCE: Duration = Duration.ofHours(1)
        private const val MAX_TEXTS = 16
        private const val STATE_DAMAGED = "state_damaged"
        private const val CORE_FOLDER = "core"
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
                val seed = DeviceSeed.loadOrCreate(secrets, generateSeed)
                val settings = vault.loadJson<SessionSettings>(SETTINGS) ?: SessionSettings()
                val jobs = vault.loadJson<List<TransferJob>>(TransferManager.STORE).orEmpty()
                // Nothing depends on these lists, so a damaged one only starts again.
                val recent = runCatching { vault.loadJson<List<PastTransfer>>(TransferManager.RECENT) }.getOrNull().orEmpty()
                val closing = runCatching { vault.loadJson<List<ClosedTransfer>>(TransferManager.CLOSING) }.getOrNull().orEmpty()
                vault.removeUnusedWorkFolders(jobs.map { it.path })
                val store = HistoryStore(vault)
                Stored(vault, seed, settings, store, store.load(), jobs, recent, closing)
            }
            val sessionScope = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext[Job]))
            return RelaySession(options, core, files, clock, io, sessionScope, stored)
        }

        private fun senderName(data: JsonElement) = data.text("deviceName")?.ifEmpty { null } ?: "Another device"
    }
}
