package com.sendcopy.app

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CornerSize
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.PeerRow
import com.sendcopy.presentation.Section

/** Asks for the device when something waits to be sent. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SendSheet(model: AppModel) {
    val state by model.send.state.collectAsStateWithLifecycle()
    val message by model.activity.message.collectAsStateWithLifecycle()
    val question = state ?: return
    ModalBottomSheet(
        model.send::cancel, Modifier.withIds(), sheetState = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded)),
        shape = MaterialTheme.shapes.extraLarge.copy(bottomStart = CornerSize(0.dp), bottomEnd = CornerSize(0.dp)),
        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
    ) {
        Column(
            Modifier.verticalScroll(rememberScrollState()).fillMaxWidth().padding(horizontal = 24.dp).padding(bottom = 24.dp).testTag("sendSheet"),
            Arrangement.spacedBy(20.dp), Alignment.CenterHorizontally,
        ) {
            UserText(question.title, style = MaterialTheme.typography.titleLarge, align = TextAlign.Center)
            // The sheet covers the messages of the page.
            message?.let { Hint(it.text, align = TextAlign.Center) }
            if (question.peers.isNotEmpty()) FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterHorizontally), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                for (peer in question.peers) Device(peer) { model.send.sendTo(peer.id) }
            }
            question.hint?.let { Hint(it, align = TextAlign.Center) }
            if (question.canUseCode) QuietButton("Use a one-time code", "useCode") {
                model.send.sendByCode()
                model.show(Section.Transfers)
            }
            LinkButton("Cancel", "cancelSend", model.send::cancel)
        }
    }
}

/** One tap on a device sends. */
@Composable
private fun Device(peer: PeerRow, send: () -> Unit) = Column(
    Modifier.width(104.dp).clip(MaterialTheme.shapes.large).clickable(peer.isOnline, onClick = send).alpha(if (peer.isOnline) 1f else 0.5f).testTag("sendTo").padding(8.dp),
    Arrangement.spacedBy(6.dp), Alignment.CenterHorizontally,
) {
    DeviceIcon(peer, 68)
    UserText(peer.name, style = MaterialTheme.typography.bodySmall, align = TextAlign.Center)
    if (!peer.isOnline) Text("Offline", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
}
