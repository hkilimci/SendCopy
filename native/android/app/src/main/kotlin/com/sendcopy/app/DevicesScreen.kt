package com.sendcopy.app

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.domain.PairingWords
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.ContactRow
import com.sendcopy.presentation.DevicesModel
import com.sendcopy.presentation.GroupCodeUi
import com.sendcopy.presentation.GroupUi
import com.sendcopy.presentation.KnownModel
import com.sendcopy.presentation.MeetingUi
import com.sendcopy.presentation.NewcomerRow
import com.sendcopy.presentation.PeerRow
import com.sendcopy.presentation.Section
import kotlinx.coroutines.launch

@Composable
fun DevicesScreen(model: AppModel, phone: Phone) {
    val devices = model.devices
    val connection by devices.connection.collectAsStateWithLifecycle()
    val group by devices.group.collectAsStateWithLifecycle()
    val newcomers by devices.newcomers.collectAsStateWithLifecycle()
    val requests by model.meetings.requests.collectAsStateWithLifecycle()
    val meeting by model.meetings.state.collectAsStateWithLifecycle()
    val groupCode by model.meetings.groupCode.collectAsStateWithLifecycle()
    val known by model.known.state.collectAsStateWithLifecycle()
    val action by model.activity.current.collectAsStateWithLifecycle()
    var question by remember { mutableStateOf<Question?>(null) }
    QuestionDialog(question) { question = null }
    KnownDialog(model) { question = it }
    Page("devices", "Devices", { SettingsButton(model) }) {
        val current = meeting?.takeIf { it.purpose == MeetingPurpose.Join }
        // The dialog shows both itself, because it covers the page.
        val code = groupCode
        if (code != null) GroupCodeDialog(code, current, requests, action == null, model)
        else {
            if (current != null) Group { Inset { MeetingSteps(current, model.meetings) } }
            else for (request in requests) Group { Inset { JoinRequest(request, action == null, model.meetings) } }
        }
        for (device in newcomers) Newcomer(device, action == null, devices)
        for (contact in known.suggestions) Suggestion(contact, model.known)
        when (val state = group) {
            is GroupUi.Unknown -> Empty(
                R.drawable.ic_devices, connection.text, if (connection.isWanted) "Your devices appear when SendCopy is connected." else "Connect to a relay to reach your other devices.",
            ) {
                if (!connection.isWanted) MainButton("Set up", "openSettings") { model.show(Section.Settings) }
                if (state.canForget) LinkButton("Forget the group…", "forgetGroup", devices::forgetGroup)
            }
            GroupUi.None -> if (meeting == null) Pairing(model, action == null, phone) { question = it }
            is GroupUi.Member -> {
                state.problem?.let { problem -> Group { Inset { Text(problem, Modifier.testTag("groupProblem")) } } }
                if (state.peers.isEmpty()) Empty(R.drawable.ic_devices, "Just this phone", "Tap Add a device, and scan the QR code with SendCopy on your other device.")
                else Group { state.peers.forEachIndexed { i, peer ->
                    if (i > 0) Line(70)
                    Device(peer, listOf(MenuAction("Remove from group…", "removeDevice", isDangerous = true) {
                        question = Question("Remove ${peer.name}?", "To come back it has to join your group again.", "Remove") { devices.remove(peer.id) }
                    })) { if (peer.isOnline) SmallButton("Send", "sendFiles") { phone.pickFiles(peer.id) } }
                } }
                Group(footer = "Your devices send to each other without a question.") {
                    ActionCell("Add a device", "addDevice", action == null && meeting == null, action = model.meetings::showGroupCode)
                    Line()
                    ActionCell("Leave this group", "leaveGroup", action == null, isDangerous = true) {
                        question = Question("Leave this group?", "This phone can then no longer send to these devices or receive from them.", "Leave", devices::leaveGroup)
                    }
                }
            }
        }
        if (known.rows.isNotEmpty()) Group("Known devices", "They are outside your group. Each device decides for itself how it receives.") {
            known.rows.forEachIndexed { i, row ->
                if (i > 0) Line(70)
                Device(row.peer, listOf(
                    MenuAction("Settings…", "known.settings") { model.known.open(row.peer.id) },
                    MenuAction("Send with a code…", "known.code") { phone.pickFiles() },
                ), row.tag) { if (row.peer.isOnline) SmallButton("Send", "sendKnown") { phone.pickFiles(row.peer.id) } }
            }
        }
    }
}

/** A device that has just joined the group. */
@Composable
private fun Newcomer(device: NewcomerRow, isIdle: Boolean, devices: DevicesModel) = Group { Inset {
    UserText(device.text, style = MaterialTheme.typography.titleMedium, maxLines = 6)
    if (device.canUndo) Answers({ QuietButton("Undo", "undoJoin", it, isIdle) { devices.undo(device.id) } }, { QuietButton("OK", "seenJoin", it) { devices.dismiss(device.id) } })
    else QuietButton("OK", "seenJoin") { devices.dismiss(device.id) }
} }

/** After a one-time code the user can save the other device. */
@Composable
fun Suggestion(contact: ContactRow, known: KnownModel) = Group { Inset {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        UserText("Save ${contact.name}?", style = MaterialTheme.typography.titleMedium)
        Hint("Then it can send to this phone without a code. To send to it, save this phone there too.")
    }
    Answers({ QuietButton("Not now", "dismissContact", it) { known.dismiss(contact.id) } }, { QuietButton("Save", "saveContact", it) { known.save(contact.id) } })
} }

@Composable
private fun Pairing(model: AppModel, isIdle: Boolean, phone: Phone, ask: (Question) -> Unit) {
    val devices = model.devices
    val canJoin by devices.canJoin.collectAsStateWithLifecycle()
    Group("Join your other devices", "On a device of the group, tap Add a device. The QR code needs no further step.") {
        Inset {
            ScanButton(model, phone, isIdle, ask)
            Hint("Or enter the four words.")
            PairingWordFields(devices)
            MainButton("Join", "join", isEnabled = canJoin, action = devices::joinGroup)
        }
    }
    Group(footer = "This phone then shows a code for your other devices.") { ActionCell("This is my first device", "createGroup", isIdle, action = devices::createGroup) }
}

/** One box for each word. Space and hyphen go to the next box, and a pasted code fills them all. */
@Composable
private fun PairingWordFields(devices: DevicesModel) {
    val focus = remember { List(PairingWords.COUNT) { FocusRequester() } }
    val scope = rememberCoroutineScope()
    fun next() {
        val empty = devices.pairingInputs.indexOfFirst { it.value.isEmpty() }
        if (empty < 0) devices.joinGroup() else focus[empty].requestFocus()
    }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        for (row in focus.indices.chunked(2)) Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (box in row) {
                val input = devices.pairingInputs[box]
                ModelTextField(
                    // The focus moves after the field has finished with this key.
                    input, { text -> devices.typeWord(box, text)?.let { scope.launch { focus[it].requestFocus() } } }, "Word ${box + 1}", "pairingInput.${box + 1}",
                    Modifier.weight(1f).focusRequester(focus[box]).onPreviewKeyEvent {
                        if (it.type == KeyEventType.KeyDown && it.key == Key.Backspace && input.value.isEmpty() && box > 0) focus[box - 1].requestFocus()
                        false
                    },
                    options = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = if (box == focus.lastIndex) ImeAction.Go else ImeAction.Next),
                    keep = { input.value }, submit = ::next,
                )
            }
        }
    }
}

/** Adds a device to the group. It shows everything that follows, until the device has joined. */
@Composable
private fun GroupCodeDialog(code: GroupCodeUi, meeting: MeetingUi?, requests: List<String>, isIdle: Boolean, model: AppModel) {
    val close = model.meetings::hideGroupCode
    val request = requests.firstOrNull()
    val message by model.activity.message.collectAsStateWithLifecycle()
    AlertDialog(
        close, confirmButton = { LinkButton("Done", "closeQr", close) }, modifier = Modifier.withIds(), shape = MaterialTheme.shapes.large,
        dismissButton = { if (meeting == null && request == null) CopyCode(code.words, model.history::copyCode) },
        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
        title = { Text("Add a device", style = MaterialTheme.typography.titleLarge) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
                if (meeting != null) MeetingSteps(meeting, model.meetings)
                else if (request != null) JoinRequest(request, isIdle, model.meetings)
                else {
                    QrCode(code.qr, "QR code of the group")
                    Text(code.words, Modifier.testTag("pairingCode"), style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
                    Hint("Scan this with SendCopy on the new device, and it joins at once. Without a camera, enter the four words there. The new device then shows a number that you type here.")
                }
                // The dialog covers the messages of the page.
                message?.let { Hint(it.text) }
            }
        },
    )
}

/** Tells about the copy itself, because the dialog covers the messages of the app. */
@Composable
private fun CopyCode(code: String, copy: (String) -> Unit) {
    var isCopied by remember { mutableStateOf(false) }
    LinkButton(if (isCopied) "Copied" else "Copy words", "copyCode") {
        copy(code)
        isCopied = true
    }
}

@Composable
private fun Device(peer: PeerRow, menu: List<MenuAction>, tag: String = "", send: @Composable () -> Unit) = Row(
    Modifier.fillMaxWidth().padding(start = 16.dp, top = 10.dp, bottom = 10.dp, end = 4.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
) {
    DeviceIcon(peer, 42)
    Column(Modifier.weight(1f)) {
        UserText(peer.name)
        if (tag.isNotEmpty()) UserText(tag, style = MaterialTheme.typography.bodySmall, maxLines = 1, color = MaterialTheme.colorScheme.primary)
        Hint(peer.detail, style = MaterialTheme.typography.bodySmall)
        if (isTight) send()
    }
    if (!isTight) send()
    Menu("device.menu", menu)
}

/** What happens when the opened known device sends something, and its tag. */
@Composable
private fun KnownDialog(model: AppModel, ask: (Question) -> Unit) {
    val known = model.known
    val opened by known.opened.collectAsStateWithLifecycle()
    val state by known.state.collectAsStateWithLifecycle()
    val typed by known.tagInput.collectAsStateWithLifecycle()
    val message by model.activity.message.collectAsStateWithLifecycle()
    val device = opened ?: return
    AlertDialog(
        known::close, confirmButton = { LinkButton("Done", "closeKnown", known::close) }, modifier = Modifier.withIds(), shape = MaterialTheme.shapes.large,
        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
        title = { UserText(device.peer.name, style = MaterialTheme.typography.titleLarge) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()).testTag("knownSettings"), Arrangement.spacedBy(8.dp)) {
                Hint("When it sends to this phone")
                Column(Modifier.selectableGroup()) {
                    for (rule in DeviceRule.entries) Choice(KnownModel.label(rule), "rule.$rule", rule == device.rule) { known.setRule(rule) }
                }
                Hint("Tag", Modifier.padding(top = 8.dp))
                ModelTextField(known.tagInput, known::typeTag, "No tag", "tagInput", options = KeyboardOptions(KeyboardCapitalization.Words, imeAction = ImeAction.Done), submit = known::saveTag)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (typed.trim() != device.tag) SmallButton("Save tag", "saveTag") { known.saveTag() }
                    for (tag in state.tags) if (tag != device.tag) SmallButton(tag, "tag") { known.saveTag(tag) }
                }
                // The dialog covers the messages of the page.
                message?.let { Hint(it.text) }
                TextButton({ ask(Question("Delete ${device.peer.name}?", "It can then send to this phone only with a new one-time code.", "Delete", known::forget)) }, Modifier.testTag("deleteKnown")) {
                    Text("Delete this device", color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyLarge)
                }
            }
        },
    )
}

/** A device in a circle. A green dot means that it can receive now, and the text next to it says the same. */
@Composable
fun DeviceIcon(peer: PeerRow, size: Int) = Box {
    Box(Modifier.size(size.dp).background(MaterialTheme.colorScheme.surfaceContainerHigh, CircleShape), Alignment.Center) {
        Icon(painterResource(if (peer.isPhone) R.drawable.ic_phone else R.drawable.ic_laptop), null, Modifier.size((size * 0.52f).dp), if (peer.isOnline) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.outline)
    }
    if (peer.isOnline) Box(
        Modifier.align(Alignment.BottomEnd).size((size * 0.28f).dp).background(MaterialTheme.colorScheme.surfaceContainerLow, CircleShape).padding(2.dp).background(MaterialTheme.colorScheme.tertiary, CircleShape),
    )
}
