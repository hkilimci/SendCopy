package com.sendcopy.app

import android.Manifest
import android.graphics.Bitmap
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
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
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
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
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import com.sendcopy.domain.DeviceRule
import com.sendcopy.domain.PairingWords
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.ContactRow
import com.sendcopy.presentation.DevicesModel
import com.sendcopy.presentation.GroupUi
import com.sendcopy.presentation.JoinRow
import com.sendcopy.presentation.KnownModel
import com.sendcopy.presentation.PeerRow
import com.sendcopy.presentation.Section
import kotlinx.coroutines.launch

@Composable
fun DevicesScreen(model: AppModel, phone: Phone) {
    val devices = model.devices
    val connection by devices.connection.collectAsStateWithLifecycle()
    val group by devices.group.collectAsStateWithLifecycle()
    val requests by devices.requests.collectAsStateWithLifecycle()
    val known by model.known.state.collectAsStateWithLifecycle()
    val action by model.activity.current.collectAsStateWithLifecycle()
    var question by remember { mutableStateOf<Question?>(null) }
    var showsQr by rememberSaveable { mutableStateOf(false) }
    QuestionDialog(question) { question = null }
    KnownDialog(model) { question = it }
    Page("devices", "Devices", { SettingsButton(model) }) {
        for (request in requests) JoinRequest(request, devices)
        for (contact in known.suggestions) Suggestion(contact, model.known)
        when (val state = group) {
            GroupUi.Unknown -> Empty(
                R.drawable.ic_devices, connection.text, if (connection.isWanted) "Your devices appear when SendCopy is connected." else "Connect to a relay to reach your other devices.",
            ) { if (!connection.isWanted) MainButton("Set up", "openSettings") { model.show(Section.Settings) } }
            GroupUi.None -> Pairing(model, action == null, phone) { question = it }
            is GroupUi.Waiting -> Group("Waiting for the group", "Accept this phone on any device of the group. It then joins by itself. If that takes longer than 10 minutes, open SendCopy again.") {
                ActionCell("Cancel the request", "cancelJoin", action == null, isDangerous = true, action = devices::cancelJoin)
            }
            is GroupUi.Member -> {
                if (showsQr) QrDialog(state.pairingCode, model.history::copyCode) { showsQr = false }
                if (state.peers.isEmpty()) Empty(R.drawable.ic_devices, "Just this phone", "Scan the QR code with your other device or enter its four words there, then accept it here.")
                else Group { state.peers.forEachIndexed { i, peer ->
                    if (i > 0) Line(70)
                    Device(peer, listOf(MenuAction("Remove from group…", "removeDevice", isDangerous = true) {
                        question = Question("Remove ${peer.name}?", "It can ask to join again with the pairing code.", "Remove") { devices.remove(peer.id) }
                    })) { if (peer.isOnline) SmallButton("Send", "sendFiles") { phone.pickFiles(peer.id) } }
                } }
                Group("Pairing code", "A device that enters it asks to join. Any device of the group can accept it.") {
                    ActionCell("Show QR code", "showQr") { showsQr = true }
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
                ), row.tag) { if (row.canReceive && row.peer.isOnline) SmallButton("Send", "sendKnown") { phone.pickFiles(row.peer.id) } }
            }
        }
    }
}

/** A device that entered the pairing code. */
@Composable
private fun JoinRequest(request: JoinRow, devices: DevicesModel) = Group { Inset {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        UserText(request.detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        UserText("${request.name} wants to join your group", style = MaterialTheme.typography.titleLarge, maxLines = 4)
    }
    Answers(
        { QuietButton("Decline", "declineJoin", it) { devices.answer(request.id, accept = false) } },
        { MainButton("Accept", "acceptJoin", it) { devices.answer(request.id, accept = true) } },
    )
} }

/** After a one-time code the user can save the other device. */
@Composable
fun Suggestion(contact: ContactRow, known: KnownModel) = Group { Inset {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        UserText("Save ${contact.name}?", style = MaterialTheme.typography.titleMedium)
        Hint("Then you can send to each other without a code.")
    }
    Answers({ QuietButton("Not now", "dismissContact", it) { known.dismiss(contact.id) } }, { QuietButton("Save", "saveContact", it) { known.save(contact.id) } })
} }

@Composable
private fun Pairing(model: AppModel, isIdle: Boolean, phone: Phone, ask: (Question) -> Unit) {
    val devices = model.devices
    val canJoin by devices.canJoin.collectAsStateWithLifecycle()
    var scans by rememberSaveable { mutableStateOf(false) }
    // Answers at once when the user has already allowed it. After two refusals Android does not ask again.
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { isAllowed ->
        if (isAllowed) scans = true
        else ask(Question("SendCopy cannot use the camera", "Allow the camera under Permissions in the settings of Android, or enter the four words.", "Open settings", phone::openAppSettings))
    }
    if (scans) ScanDialog({ text ->
        scans = false
        if (text != null) devices.scanned(text) else model.activity.note("The camera does not work now. Enter the four words instead.")
    }) { scans = false }
    Group("Enter the code of your other device", "A device of that group must accept this phone.") {
        Inset {
            PairingWordFields(devices)
            MainButton("Join", "join", isEnabled = canJoin, action = devices::joinGroup)
            QuietButton("Scan QR code", "scanQr", isEnabled = isIdle) { camera.launch(Manifest.permission.CAMERA) }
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

/** The pairing code for the camera of another phone. */
@Composable
private fun QrDialog(code: String, copy: (String) -> Unit, close: () -> Unit) = AlertDialog(
    close, confirmButton = { LinkButton("Done", "closeQr", close) }, dismissButton = { CopyCode(code, copy) }, modifier = Modifier.withIds(), shape = MaterialTheme.shapes.large,
    containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
    title = { Text("Pairing code", style = MaterialTheme.typography.titleLarge) },
    text = {
        Column(Modifier.verticalScroll(rememberScrollState()), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
            // A scanner needs dark modules on a light ground, also in the dark appearance.
            Image(
                remember(code) { qrCode(code) }, "QR code of the pairing code",
                Modifier.widthIn(max = 260.dp).fillMaxWidth().aspectRatio(1f).background(Color.White, MaterialTheme.shapes.medium).padding(16.dp).testTag("qrCode"), filterQuality = FilterQuality.None,
            )
            Text(code, Modifier.testTag("pairingCode"), style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
            Hint("Tap Scan QR code in Devices on the other phone, or enter these words. Then accept it here.")
        }
    },
)

/** Tells about the copy itself, because the dialog covers the messages of the app. */
@Composable
private fun CopyCode(code: String, copy: (String) -> Unit) {
    var isCopied by remember { mutableStateOf(false) }
    LinkButton(if (isCopied) "Copied" else "Copy", "copyCode") {
        copy(code)
        isCopied = true
    }
}

/** One pixel for each module. */
private fun qrCode(text: String): ImageBitmap {
    val modules = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, 0, 0, mapOf(EncodeHintType.MARGIN to 0, EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M))
    val pixels = IntArray(modules.width * modules.height) { if (modules[it % modules.width, it / modules.width]) 0xFF000000.toInt() else 0xFFFFFFFF.toInt() }
    return Bitmap.createBitmap(pixels, modules.width, modules.height, Bitmap.Config.ARGB_8888).asImageBitmap()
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
