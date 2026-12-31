package com.sendcopy.app

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.OfferRow
import com.sendcopy.presentation.PastRow
import com.sendcopy.presentation.ShareUi
import com.sendcopy.presentation.TextOfferUi
import com.sendcopy.presentation.TransferPhase
import com.sendcopy.presentation.TransferRow
import com.sendcopy.presentation.TransfersModel
import com.sendcopy.presentation.TransfersUi
import java.time.Instant

@Composable
fun TransfersScreen(model: AppModel, phone: Phone) {
    val transfers = model.transfers
    val state by transfers.state.collectAsStateWithLifecycle()
    val share by transfers.share.collectAsStateWithLifecycle()
    val known by model.known.state.collectAsStateWithLifecycle()
    val meeting by model.meetings.state.collectAsStateWithLifecycle()
    val action by model.activity.current.collectAsStateWithLifecycle()
    var question by remember { mutableStateOf<Question?>(null) }
    QuestionDialog(question) { question = null }
    Page("transfers", "Transfers", { SettingsButton(model) }) {
        for (offer in state.textOffers) TextOffer(offer, transfers)
        for (offer in state.offers) Offer(offer, transfers)
        val current = meeting?.takeIf { it.purpose == MeetingPurpose.Transfer }
        if (current != null) Group { Inset { MeetingSteps(current, model.meetings) } } else share?.let { ShareCode(it, transfers) }
        for (contact in known.suggestions) Suggestion(contact, model.known)
        if (state.isPreparing) Group { Inset {
            Text("Preparing files…")
            LinearProgressIndicator(Modifier.fillMaxWidth())
        } }
        if (state.rows.isNotEmpty()) Transfers(state, transfers) { question = it }
        MainButton("Send files", "pickFiles") { phone.pickFiles() }
        if (meeting == null) EnterCode(model, phone, action == null) { question = it }
        if (state.recent.isNotEmpty()) Recent(state.recent, transfers)
    }
}

@Composable
private fun Recent(rows: List<PastRow>, transfers: TransfersModel) = Group("Recent transfers") {
    ActionCell("Clear list", "clearRecent") { transfers.clearRecent() }
    for (row in rows) {
        Line()
        Past(row)
    }
}

@Composable
private fun Past(row: PastRow) = Row(
    Modifier.testTag("pastTransfer").fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp).semantics(mergeDescendants = true) {},
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
) {
    Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
        UserText(row.title)
        UserText("${row.device} · ${endTime(row.ended)}", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        row.note?.let { UserText(it, style = MaterialTheme.typography.bodyMedium, maxLines = 4, color = MaterialTheme.colorScheme.onSurfaceVariant) }
    }
    Text(
        row.result, style = MaterialTheme.typography.bodyMedium, fontWeight = if (row.hasFailed) FontWeight.SemiBold else null,
        color = if (row.hasFailed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
    )
}

/** Today only the time, otherwise also the date. Android knows whether the user wants 24 hours. */
@Composable
private fun endTime(ended: Instant): String {
    val millis = ended.toEpochMilli()
    val date = if (DateUtils.isToday(millis)) 0 else DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH
    return DateUtils.formatDateTime(LocalContext.current, millis, DateUtils.FORMAT_SHOW_TIME or date)
}

@Composable
private fun TextOffer(offer: TextOfferUi, transfers: TransfersModel) = Group { Inset {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        UserText(offer.title, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        UserText(offer.text, style = MaterialTheme.typography.titleLarge, maxLines = 5)
    }
    Answers({ QuietButton("Decline", "declineText", it) { transfers.answerText(offer.id, accept = false) } }, { MainButton("Accept", "acceptText", it) { transfers.answerText(offer.id, accept = true) } })
} }

@Composable
private fun Offer(offer: OfferRow, transfers: TransfersModel) = Group(footer = if (!offer.isClipboard) "“Accept all” also takes the next files, until none arrive for two minutes." else null) { Inset {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        UserText(offer.detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        UserText(offer.title, style = MaterialTheme.typography.titleLarge, maxLines = 4)
    }
    Answers({ QuietButton("Decline", "decline", it) { transfers.decline(offer.id) } }, { MainButton("Accept", "accept", it) { transfers.accept(offer.id) } })
    if (!offer.isClipboard) Box(Modifier.fillMaxWidth(), Alignment.Center) { LinkButton("Accept all", "acceptAll") { transfers.accept(offer.id, all = true) } }
} }

@Composable
private fun Transfers(state: TransfersUi, transfers: TransfersModel, ask: (Question) -> Unit) = Group {
    state.rows.forEachIndexed { i, row ->
        if (i > 0) Line()
        Transfer(row, transfers, ask)
    }
    val stopped = state.stoppedIds
    if (stopped.size > 1) {
        Line()
        ActionCell("Retry all", "retryAll") { transfers.retry() }
        Line()
        ActionCell("Discard all", "discardAll", isDangerous = true) {
            ask(Question("Discard ${stopped.size} transfers?", "They also end on the other devices.", "Discard") { transfers.discardStopped(stopped) })
        }
    }
}

@Composable
private fun Transfer(row: TransferRow, transfers: TransfersModel, ask: (Question) -> Unit) = Row(
    Modifier.testTag("transfer").padding(start = 16.dp, top = 10.dp, bottom = 10.dp, end = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
) {
    Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        UserText(row.title)
        val percent = row.percent
        if (percent != null) LinearProgressIndicator({ percent / 100f }, Modifier.fillMaxWidth().padding(vertical = 4.dp))
        UserText(
            row.detail, style = MaterialTheme.typography.bodySmall, maxLines = 4,
            color = if (row.phase == TransferPhase.Stopped) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
    if (row.phase == TransferPhase.Stopped) {
        SmallButton("Retry", "retry") { transfers.retry(row.id) }
        IconAction(R.drawable.ic_close, "Discard", "discard") { ask(Question("Discard this transfer?", row.discardText, "Discard") { transfers.discard(row.id) }) }
    } else if (row.phase != TransferPhase.Saving) IconAction(R.drawable.ic_close, "Cancel", "cancel") { transfers.cancel(row.id) }
}

@Composable
private fun ShareCode(share: ShareUi, transfers: TransfersModel) = Group("One-time code", "Scan this with SendCopy on the other device, or enter the code there and type its number here.") {
    Column(Modifier.fillMaxWidth().padding(16.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
        UserText(share.title, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        QrCode(share.qr, "QR code of the one-time code")
        LimitedText(1.4f) { SelectionContainer { Text(share.code, Modifier.testTag("oneTimeCode"), style = MaterialTheme.typography.displaySmall) } }
        Hint(share.countdown)
    }
    Line()
    ActionCell("Cancel the code", "cancelCode", isDangerous = true, action = transfers::cancelShare)
}

@Composable
private fun EnterCode(model: AppModel, phone: Phone, isIdle: Boolean, ask: (Question) -> Unit) = Group("Received a code?", "For a device outside your group, on the same relay.") {
    val transfers = model.transfers
    val canClaim by transfers.canClaim.collectAsStateWithLifecycle()
    Inset {
        ModelTextField(
            transfers.codeInput, transfers::typeCode, "Six digits", "codeInput", style = MaterialTheme.typography.bodyLarge.copy(textAlign = TextAlign.Start),
            options = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Go), submit = { if (canClaim) transfers.claim() },
        )
        QuietButton("Receive", "claim", isEnabled = canClaim, action = transfers::claim)
        ScanButton(model, phone, isIdle, ask)
    }
}
