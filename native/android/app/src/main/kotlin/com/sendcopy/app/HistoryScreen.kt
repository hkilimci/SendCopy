package com.sendcopy.app

import android.graphics.BitmapFactory
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipKind
import com.sendcopy.domain.PngImage
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.ClipDetail
import com.sendcopy.presentation.ClipRow
import com.sendcopy.presentation.HistoryModel
import com.sendcopy.presentation.Preview
import com.sendcopy.presentation.Texts
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
fun HistoryScreen(model: AppModel, phone: Phone) {
    val detail by model.history.detail.collectAsStateWithLifecycle()
    detail?.let { DetailScreen(it, model, phone) } ?: ListScreen(model)
}

@Composable
private fun ListScreen(model: AppModel) {
    val history = model.history
    val state by history.state.collectAsStateWithLifecycle()
    val filter by history.filter.collectAsStateWithLifecycle()
    var question by remember { mutableStateOf<Question?>(null) }
    QuestionDialog(question) { question = null }
    Box(Modifier.widthIn(max = MaxWidth + 40.dp).fillMaxSize()) {
        // The last item can be scrolled above the button.
        LazyColumn(Modifier.fillMaxSize().testTag("history"), contentPadding = PaddingValues(20.dp, 0.dp, 20.dp, 96.dp)) {
            item(key = "title") {
                PageTitle("History") {
                    if (state.canClear) Menu("history.menu", listOf(MenuAction("Clear history…", "clearHistory", isDangerous = true) {
                        question = Question("Clear the history?", "Pinned items and files in Downloads stay.", "Clear", history::clear)
                    }))
                    SettingsButton(model)
                }
            }
            // Without content there is nothing to find.
            if (state.canClear) item(key = "search") {
                Column(Modifier.padding(top = 8.dp, bottom = 12.dp), Arrangement.spacedBy(4.dp)) {
                    ModelTextField(history.search, history::search, "Search", "search", icon = R.drawable.ic_search, clear = { history.search("") })
                    Filters(filter, history)
                }
            }
            itemsIndexed(state.rows, { _, row -> row.id.toString() }) { i, row ->
                // The rows look like one area, also while only some of them exist.
                val top = if (i == 0) 20.dp else 0.dp
                val bottom = if (i == state.rows.lastIndex) 20.dp else 0.dp
                Column(Modifier.animateItem().clip(RoundedCornerShape(top, top, bottom, bottom)).background(MaterialTheme.colorScheme.surfaceContainerLow)) {
                    if (i > 0) Line()
                    Item(row, history)
                }
            }
            state.emptyText?.let { text ->
                item(key = "empty") {
                    if (state.canClear) Empty(R.drawable.ic_search, "No matches", "Try another word or another kind.")
                    else Empty(R.drawable.ic_paste, "Nothing here yet", text)
                }
            }
        }
        PasteButton(Modifier.align(Alignment.BottomCenter).padding(16.dp), history::addFromClipboard)
    }
}

/** The one action of the page. A word says more than a plus. */
@Composable
private fun PasteButton(modifier: Modifier, action: () -> Unit) = Button(
    action, modifier.testTag("addFromClipboard"), shape = CircleShape,
    colors = ButtonDefaults.buttonColors(MaterialTheme.colorScheme.primaryContainer, MaterialTheme.colorScheme.onPrimaryContainer),
    elevation = ButtonDefaults.buttonElevation(6.dp, 2.dp), contentPadding = PaddingValues(24.dp, 14.dp, 28.dp, 14.dp),
) {
    Icon(painterResource(R.drawable.ic_paste), null, Modifier.padding(end = 8.dp).size(22.dp))
    Text("Paste")
}

@Composable
private fun Filters(selected: ClipKind?, history: HistoryModel) = Row(Modifier.horizontalScroll(rememberScrollState())) {
    for (kind in listOf(null) + ClipKind.entries) {
        val isSelected = kind == selected
        Box(
            Modifier.selectable(isSelected, role = Role.RadioButton) { history.filter(kind) }.minimumInteractiveComponentSize().testTag("filter.${kind ?: "All"}"), Alignment.Center,
        ) {
            Text(
                kind?.let(Texts::kind) ?: "All",
                Modifier.background(if (isSelected) MaterialTheme.colorScheme.onSurface else Color.Transparent, CircleShape).padding(horizontal = 14.dp, vertical = 6.dp),
                if (isSelected) MaterialTheme.colorScheme.surface else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium,
            )
        }
    }
}

/** A tap opens the item, and a long press shows what can be done with it. */
@Composable
private fun Item(row: ClipRow, history: HistoryModel) = Box {
    var isMenuOpen by remember { mutableStateOf(false) }
    Row(
        Modifier.fillMaxWidth().combinedClickable(onLongClickLabel = "More actions", onLongClick = { isMenuOpen = true }) { history.open(row.id) }.testTag("item").padding(start = 16.dp, top = 12.dp, bottom = 12.dp, end = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
            val image = if (row.kind == ClipKind.Image) picture(row.id, 480) { history.entry(row.id)?.part(ClipFormat.Png)?.data } else null
            // A picture says what it is.
            if (image != null) Image(image, "Copied image", Modifier.fillMaxWidth().height(132.dp).clip(MaterialTheme.shapes.small), contentScale = ContentScale.Crop)
            else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (row.kind == ClipKind.File) Icon(painterResource(R.drawable.ic_file), null, Modifier.size(22.dp), MaterialTheme.colorScheme.onSurfaceVariant)
                UserText(row.title, maxLines = 3)
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (row.isPinned) Icon(painterResource(R.drawable.ic_pin), "Pinned", Modifier.padding(end = 4.dp).size(14.dp), MaterialTheme.colorScheme.onSurfaceVariant)
                UserText("${row.detail.substringAfter(" · ")} · ${row.age}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        IconAction(R.drawable.ic_copy, "Copy", "copyItem", MaterialTheme.colorScheme.primary) { history.copy(row.id) }
    }
    MenuList(isMenuOpen, listOf(
        MenuAction(if (row.isPinned) "Unpin" else "Pin", "pinItem") { history.togglePin(row.id) },
        MenuAction("Delete", "deleteItem", isDangerous = true) { history.delete(row.id) },
    )) { isMenuOpen = false }
}

/** Decodes an image in the background, and not larger than needed. */
@Composable
private fun picture(key: Any, side: Int, png: () -> ByteArray?): ImageBitmap? {
    val image by produceState<ImageBitmap?>(null, key) {
        value = withContext(Dispatchers.Default) {
            val data = png()?.takeIf(PngImage::isSafe) ?: return@withContext null
            val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(data, 0, data.size, options)
            options.inSampleSize = maxOf(1, minOf(options.outWidth, options.outHeight) / side)
            options.inJustDecodeBounds = false
            BitmapFactory.decodeByteArray(data, 0, data.size, options)?.asImageBitmap()
        }
    }
    return image
}

@Composable
private fun DetailScreen(detail: ClipDetail, model: AppModel, phone: Phone) {
    val history = model.history
    val row = detail.row
    BackHandler(onBack = history::closeDetail)
    Column(Modifier.widthIn(max = MaxWidth + 40.dp).fillMaxSize().testTag("detail")) {
        Row(Modifier.padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            IconAction(R.drawable.ic_back, "Back", "back", MaterialTheme.colorScheme.primary, history::closeDetail)
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                UserText(row.detail.substringAfter(" · "), style = MaterialTheme.typography.titleMedium, maxLines = 1)
                Hint(row.age, style = MaterialTheme.typography.bodySmall)
            }
            Menu("detail.menu", listOfNotNull(
                MenuAction(if (row.isPinned) "Unpin" else "Pin", "pin") { history.togglePin(row.id) },
                MenuAction("Copy as plain text", "copyPlain") { history.copy(row.id, isPlain = true) }.takeIf { detail.hasFormatting },
                MenuAction("Delete", "delete", isDangerous = true) { history.delete(row.id) },
            ))
        }
        Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp, vertical = 16.dp), Arrangement.spacedBy(16.dp)) { Content(detail, phone) }
        Row(Modifier.padding(horizontal = 20.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp)) {
            QuietButton("Send", "send", Modifier.weight(1f)) { history.entry(row.id)?.let(model.send::begin) }
            MainButton("Copy", "copy", Modifier.weight(1f)) { history.copy(row.id) }
        }
    }
}

@Composable
private fun Content(detail: ClipDetail, phone: Phone) {
    when (val preview = detail.preview) {
        is Preview.Text -> {
            SelectionContainer { Text(preview.text, style = MaterialTheme.typography.titleLarge.copy(fontWeight = MaterialTheme.typography.bodyLarge.fontWeight, lineHeight = MaterialTheme.typography.headlineSmall.lineHeight)) }
            if (preview.isCut) Hint("The preview ends here. Copy and Send use the complete text.")
        }
        is Preview.Image -> picture(detail.row.id, 1600) { preview.png }?.let {
            Image(it, "Copied image", Modifier.fillMaxWidth().clip(MaterialTheme.shapes.medium), contentScale = ContentScale.FillWidth)
        }
        is Preview.Files -> Group {
            for ((i, file) in preview.files.withIndex()) {
                if (i > 0) Line()
                Cell(Modifier.testTag("openFile"), { phone.open(file) }) {
                    Icon(painterResource(R.drawable.ic_file), null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    UserText(file.name, Modifier.weight(1f), maxLines = 6)
                    Text("Open", color = MaterialTheme.colorScheme.primary)
                }
            }
        }
        is Preview.Nothing -> Hint(preview.reason)
    }
}
