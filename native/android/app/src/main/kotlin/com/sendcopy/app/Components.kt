package com.sendcopy.app

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTagsAsResourceId
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.flow.StateFlow

/** Wide lines are hard to read on a tablet. */
val MaxWidth = 620.dp
private val Edge = 20.dp

/** Gives tests from outside the app the test tags as IDs. Each window needs it: the page, a menu, a question and the sheet. */
@OptIn(ExperimentalComposeUiApi::class)
fun Modifier.withIds() = semantics { testTagsAsResourceId = true }

/** Titles and the labels of the sections are large or stand side by side, so they grow less than other text. */
@Composable
fun LimitedText(limit: Float, content: @Composable () -> Unit) {
    val density = LocalDensity.current
    CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(limit)), content)
}

/** Then things that usually stand side by side need their own lines. A narrow phone gets there with smaller text than a wide one. */
val isTight @Composable get() = LocalWindowInfo.current.containerDpSize.width / LocalDensity.current.fontScale < 250.dp

/** The large title of a page. It scrolls away with the content. */
@Composable
fun PageTitle(title: String, actions: @Composable RowScope.() -> Unit = {}) = Row(
    Modifier.fillMaxWidth().padding(start = 4.dp, top = 20.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically,
) {
    LimitedText(1.3f) { Text(title, Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.headlineLarge) }
    actions()
}

/** A page that scrolls. */
@Composable
fun Page(tag: String, title: String, actions: @Composable RowScope.() -> Unit = {}, content: @Composable ColumnScope.() -> Unit) = Column(
    Modifier.fillMaxSize().verticalScroll(rememberScrollState()).testTag(tag).padding(horizontal = Edge).padding(bottom = 32.dp),
    horizontalAlignment = Alignment.CenterHorizontally,
) {
    Column(Modifier.widthIn(max = MaxWidth).fillMaxWidth(), Arrangement.spacedBy(24.dp)) {
        PageTitle(title, actions)
        content()
    }
}

/** Things that belong together, on one white area. The explanation stands below it and not between them. */
@Composable
fun Group(title: String? = null, footer: String? = null, content: @Composable ColumnScope.() -> Unit) = Column(Modifier.fillMaxWidth()) {
    if (title != null) Text(
        title, Modifier.padding(start = 16.dp, end = 16.dp, bottom = 8.dp).semantics { heading() }, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium,
    )
    Surface(Modifier.fillMaxWidth(), MaterialTheme.shapes.large, MaterialTheme.colorScheme.surfaceContainerLow) { Column(content = content) }
    if (footer != null) Hint(footer, Modifier.padding(start = 16.dp, top = 8.dp, end = 16.dp), MaterialTheme.typography.bodySmall)
}

/** The content of a [Group] that is not a list of [Cell]s. */
@Composable
fun Inset(content: @Composable ColumnScope.() -> Unit) = Column(Modifier.fillMaxWidth().padding(16.dp), Arrangement.spacedBy(12.dp), content = content)

@Composable
fun Line(start: Int = 16) = HorizontalDivider(Modifier.padding(start = start.dp), 0.5.dp)

/** One line of a list. */
@Composable
fun Cell(modifier: Modifier = Modifier, action: (() -> Unit)? = null, content: @Composable RowScope.() -> Unit) = Row(
    Modifier.fillMaxWidth().then(if (action == null) Modifier else Modifier.clickable(onClick = action)).then(modifier).heightIn(min = 52.dp).padding(horizontal = 16.dp, vertical = 12.dp),
    Arrangement.spacedBy(14.dp), Alignment.CenterVertically, content,
)

/** A line that does something. */
@Composable
fun ActionCell(text: String, tag: String, isEnabled: Boolean = true, isDangerous: Boolean = false, action: () -> Unit) = Box(
    Modifier.fillMaxWidth().clickable(isEnabled, onClick = action).testTag(tag).heightIn(min = 52.dp).padding(horizontal = 16.dp, vertical = 12.dp), Alignment.CenterStart,
) {
    val color = if (isDangerous) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary
    Text(text, color = if (isEnabled) color else MaterialTheme.colorScheme.outline)
}

/** A line with a switch. */
@Composable
fun SwitchCell(text: String, tag: String, isOn: Boolean, change: (Boolean) -> Unit, detail: String? = null) = Cell(Modifier.toggleable(isOn, role = Role.Switch, onValueChange = change).testTag(tag)) {
    if (detail == null) Text(text, Modifier.weight(1f))
    else Column(Modifier.weight(1f)) {
        UserText(text)
        Hint(detail, style = MaterialTheme.typography.bodySmall)
    }
    Switch(isOn, null, colors = SwitchDefaults.colors(
        checkedThumbColor = Color.White, checkedTrackColor = MaterialTheme.colorScheme.tertiary, uncheckedThumbColor = Color.White,
        uncheckedTrackColor = MaterialTheme.colorScheme.surfaceContainerHigh, uncheckedBorderColor = MaterialTheme.colorScheme.surfaceContainerHigh,
    ))
}

/** One of several answers. Only one of them is chosen. */
@Composable
fun Choice(text: String, tag: String, isSelected: Boolean, modifier: Modifier = Modifier, choose: () -> Unit) = Row(
    Modifier.fillMaxWidth().selectable(isSelected, role = Role.RadioButton, onClick = choose).testTag(tag).heightIn(min = 48.dp).then(modifier),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
) {
    Text(text, Modifier.weight(1f), MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.bodyLarge)
    if (isSelected) Icon(painterResource(R.drawable.ic_check), null, tint = MaterialTheme.colorScheme.primary)
}

/** Lets the user choose one of [choices], and closes at once. */
@Composable
fun <T> ChoiceDialog(title: String, choices: List<T>, selected: T, label: (T) -> String, tag: (T) -> String, choose: (T) -> Unit, close: () -> Unit) = AlertDialog(
    close, confirmButton = { LinkButton("Cancel", "dismiss", close) }, modifier = Modifier.withIds(), shape = MaterialTheme.shapes.large,
    containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
    title = { Text(title, style = MaterialTheme.typography.titleLarge) },
    text = {
        Column(Modifier.selectableGroup().verticalScroll(rememberScrollState())) {
            for (choice in choices) Choice(label(choice), tag(choice), choice == selected) {
                choose(choice)
                close()
            }
        }
    },
)

/** A line that leads to another page. */
@Composable
fun LinkCell(text: String, tag: String, open: () -> Unit) = Cell(Modifier.testTag(tag), open) {
    Text(text, Modifier.weight(1f))
    Icon(painterResource(R.drawable.ic_chevron), null, tint = MaterialTheme.colorScheme.outline)
}

/** Two answers. A narrow page shows them below each other. */
@Composable
fun Answers(no: @Composable (Modifier) -> Unit, yes: @Composable (Modifier) -> Unit) = if (isTight) {
    yes(Modifier)
    no(Modifier)
} else Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
    no(Modifier.weight(1f))
    yes(Modifier.weight(1f))
}

@Composable
fun Hint(text: String, modifier: Modifier = Modifier, style: TextStyle = MaterialTheme.typography.bodyMedium, align: TextAlign? = null) =
    Text(text, modifier, MaterialTheme.colorScheme.onSurfaceVariant, style = style, textAlign = align)

/** Text of the user or of another device. It has any length, so it may end with dots. */
@Composable
fun UserText(text: String, modifier: Modifier = Modifier, style: TextStyle = MaterialTheme.typography.bodyLarge, maxLines: Int = 2, color: Color = Color.Unspecified, align: TextAlign? = null) =
    Text(text, modifier.testTag("userText"), color, style = style, maxLines = maxLines, overflow = TextOverflow.Ellipsis, textAlign = align)

/** The one thing that a person most likely wants here. A page has at most one, except for offers. */
@Composable
fun MainButton(text: String, tag: String, modifier: Modifier = Modifier, isEnabled: Boolean = true, action: () -> Unit) = WideButton(
    text, tag, modifier, isEnabled, MaterialTheme.colorScheme.primaryContainer, MaterialTheme.colorScheme.onPrimaryContainer, action,
)

@Composable
fun QuietButton(text: String, tag: String, modifier: Modifier = Modifier, isEnabled: Boolean = true, action: () -> Unit) = WideButton(
    text, tag, modifier, isEnabled, MaterialTheme.colorScheme.surfaceContainerHigh, MaterialTheme.colorScheme.onSurface, action,
)

@Composable
private fun WideButton(text: String, tag: String, modifier: Modifier, isEnabled: Boolean, color: Color, content: Color, action: () -> Unit) = Button(
    action, modifier.fillMaxWidth().heightIn(min = 50.dp).testTag(tag), isEnabled, MaterialTheme.shapes.medium,
    ButtonDefaults.buttonColors(color, content, MaterialTheme.colorScheme.surfaceContainerHigh, MaterialTheme.colorScheme.outline),
    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 12.dp),
) { Text(text, textAlign = TextAlign.Center) }

/** A small button at the end of a line. */
@Composable
fun SmallButton(text: String, tag: String, isEnabled: Boolean = true, action: () -> Unit) = Button(
    action, Modifier.testTag(tag), isEnabled, CircleShape,
    ButtonDefaults.buttonColors(MaterialTheme.colorScheme.surfaceContainerHigh, MaterialTheme.colorScheme.primary, MaterialTheme.colorScheme.surfaceContainerHigh, MaterialTheme.colorScheme.outline),
    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 6.dp),
) { Text(text, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = MaterialTheme.typography.labelLarge.fontWeight)) }

@Composable
fun LinkButton(text: String, tag: String, action: () -> Unit) = TextButton(action, Modifier.testTag(tag)) { Text(text, style = MaterialTheme.typography.bodyLarge) }

@Composable
fun IconAction(icon: Int, label: String, tag: String, tint: Color = MaterialTheme.colorScheme.onSurfaceVariant, action: () -> Unit) =
    IconButton(action, Modifier.testTag(tag)) { Icon(painterResource(icon), label, tint = tint) }

/** A page or a list without content says in one place what to do. */
@Composable
fun Empty(icon: Int, title: String, text: String, content: @Composable ColumnScope.() -> Unit = {}) = Column(
    Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 48.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally,
) {
    Icon(painterResource(icon), null, Modifier.size(56.dp).padding(bottom = 4.dp), MaterialTheme.colorScheme.outline)
    Text(title, style = MaterialTheme.typography.titleLarge, textAlign = TextAlign.Center)
    Hint(text, Modifier.padding(bottom = 16.dp), MaterialTheme.typography.bodyLarge, TextAlign.Center)
    content()
}

/** One entry of a [Menu]. */
class MenuAction(val label: String, val tag: String, val isDangerous: Boolean = false, val action: () -> Unit)

@Composable
fun Menu(tag: String, actions: List<MenuAction>) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        IconAction(R.drawable.ic_more, "More actions", tag) { isOpen = true }
        MenuList(isOpen, actions) { isOpen = false }
    }
}

/** The open menu alone, for a place that has no button for it. */
@Composable
fun MenuList(isOpen: Boolean, actions: List<MenuAction>, close: () -> Unit) = DropdownMenu(isOpen, close, Modifier.withIds(), shape = MaterialTheme.shapes.medium) {
    for (entry in actions) DropdownMenuItem({
        Text(entry.label, color = if (entry.isDangerous) MaterialTheme.colorScheme.error else Color.Unspecified, style = MaterialTheme.typography.bodyLarge)
    }, {
        close()
        entry.action()
    }, Modifier.testTag(entry.tag))
}

/** Asks before something is lost. */
class Question(val title: String, val text: String, val button: String, val action: () -> Unit)

@Composable
fun QuestionDialog(question: Question?, cancel: () -> Unit = {}, close: () -> Unit) {
    if (question != null) AlertDialog(
        { close(); cancel() },
        confirmButton = {
            TextButton({
                close()
                question.action()
            }, Modifier.testTag("confirm")) { Text(question.button, color = MaterialTheme.colorScheme.error) }
        },
        modifier = Modifier.withIds(),
        dismissButton = { LinkButton("Cancel", "dismiss") { close(); cancel() } },
        title = { Text(question.title, style = MaterialTheme.typography.titleLarge) },
        text = { Hint(question.text, style = MaterialTheme.typography.bodyLarge) },
        shape = MaterialTheme.shapes.large,
        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
    )
}

/** The model owns the text. The copy here follows each key at once, so that the cursor does not jump. */
@Composable
fun ModelTextField(
    model: StateFlow<String>, type: (String) -> Unit, label: String, tag: String, modifier: Modifier = Modifier, isEnabled: Boolean = true, icon: Int? = null,
    options: KeyboardOptions = KeyboardOptions.Default, style: TextStyle = MaterialTheme.typography.bodyLarge, clear: (() -> Unit)? = null,
    /** What stays of a typed text. */
    keep: (String) -> String = { it }, submit: () -> Unit = {},
) {
    val text = remember(model) { TextFieldState(model.value) }
    LaunchedEffect(model) { model.collect { if (!text.text.contentEquals(it)) text.setTextAndPlaceCursorAtEnd(it) } }
    Row(
        modifier.fillMaxWidth().clip(MaterialTheme.shapes.medium).background(MaterialTheme.colorScheme.surfaceContainerHigh).heightIn(min = 48.dp).padding(start = 14.dp),
        Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
        if (icon != null) Icon(painterResource(icon), null, Modifier.size(20.dp), MaterialTheme.colorScheme.onSurfaceVariant)
        val color = if (isEnabled) LocalContentColor.current else MaterialTheme.colorScheme.onSurfaceVariant
        BasicTextField(
            text,
            Modifier.weight(1f).semantics { contentDescription = label }.testTag(tag).padding(vertical = 12.dp),
            isEnabled,
            inputTransformation = {
                val typed = asCharSequence().toString()
                type(typed)
                val kept = keep(typed)
                if (kept != typed) replace(0, length, kept)
            },
            textStyle = style.copy(color = color), keyboardOptions = options,
            onKeyboardAction = { submit() }, lineLimits = TextFieldLineLimits.SingleLine,
            cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
            decorator = { field ->
                Box {
                    if (text.text.isEmpty()) Text(label, color = MaterialTheme.colorScheme.onSurfaceVariant, style = style, textAlign = style.textAlign, modifier = Modifier.fillMaxWidth())
                    field()
                }
            },
        )
        if (clear != null && text.text.isNotEmpty()) IconAction(R.drawable.ic_close, "Clear", "$tag.clear", action = clear) else Box(Modifier.size(6.dp))
    }
}
