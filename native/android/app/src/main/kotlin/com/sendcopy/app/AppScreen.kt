package com.sendcopy.app

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.Crossfade
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.sendcopy.domain.MeetingPurpose
import com.sendcopy.domain.StoredFile
import com.sendcopy.platform.Host
import com.sendcopy.platform.Startup
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.GroupUi
import com.sendcopy.presentation.Section
import com.sendcopy.presentation.Texts
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.filterNotNull

/** What the screens need from Android. */
interface Phone {
    val hasNotifications: StateFlow<Boolean>
    /** Without a device the user chooses it afterwards. */
    fun pickFiles(peerId: String? = null)
    fun open(file: StoredFile)
    fun askForNotificationsOnce()
    fun openNotificationSettings()
    /** The page of SendCopy in the settings of Android, with its permissions and its use of the battery. */
    fun openAppSettings()
    /** The page of Android that lets SendCopy read notifications. */
    fun openCodeAccess()
    /** Lets the user choose a computer that is near, with Bluetooth. */
    fun pairComputer()
    fun openPrivacyPolicy()
}

@Composable
fun StartScreen(host: Host, phone: Phone) {
    val startup by host.startup.collectAsStateWithLifecycle()
    when (val state = startup) {
        is Startup.Ready -> {
            val settings by state.model.settings.state.collectAsStateWithLifecycle()
            SendCopyTheme(settings.appearance) { AppScreen(state.model, phone) }
        }
        is Startup.Failed -> SendCopyTheme { FailedScreen(state.message, host::start) }
        Startup.Running -> SendCopyTheme { Surface(Modifier.fillMaxSize()) { Box(contentAlignment = Alignment.Center) { CircularProgressIndicator(strokeWidth = 2.dp) } } }
    }
}

@Composable
fun FailedScreen(message: String, retry: () -> Unit) = Alone {
    Empty(R.drawable.ic_close, "SendCopy cannot start", "$message The saved data was not changed.") { MainButton("Try again", "retryStart", action = retry) }
}

/** A page without the sections. */
@Composable
private fun Alone(content: @Composable () -> Unit) = Surface(Modifier.fillMaxSize().withIds()) {
    Box(Modifier.windowInsetsPadding(WindowInsets.safeDrawing).imePadding(), Alignment.Center) {
        Box(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 24.dp, vertical = 16.dp).widthIn(max = 420.dp)) { content() }
    }
}

@Composable
fun AppScreen(model: AppModel, phone: Phone) {
    val connection by model.devices.connection.collectAsStateWithLifecycle()
    var isNew by rememberSaveable { mutableStateOf(model.section.value == Section.Settings && !connection.isWanted) }
    LaunchedEffect(connection.isOnline) {
        if (isNew && connection.isOnline) {
            isNew = false
            // The next step is to pair.
            model.show(Section.Devices)
        }
    }
    Crossfade(isNew) {
        if (it) Welcome(model) {
            isNew = false
            model.show(Section.History)
        } else Sections(model, phone)
    }
    SendSheet(model)
    val question by model.devices.question.collectAsStateWithLifecycle()
    // The model takes the question away.
    QuestionDialog(question?.let { Question(it.title, it.text, it.button) { model.devices.answer(true) } }, { model.devices.answer(false) }) {}
}

/** The first thing that a person sees. One tap is enough, because SendCopy has a relay of its own. */
@Composable
private fun Welcome(model: AppModel, skip: () -> Unit) = Alone {
    val action by model.activity.current.collectAsStateWithLifecycle()
    val message by model.activity.message.collectAsStateWithLifecycle()
    val isOwn by model.devices.usesOwnRelay.collectAsStateWithLifecycle()
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        Image(painterResource(R.drawable.ic_launcher_foreground), null, Modifier.size(144.dp))
        LimitedText(1.4f) { Text("Copy here.\nPaste there.", style = MaterialTheme.typography.headlineLarge, textAlign = TextAlign.Center) }
        Hint(if (isOwn) "Your devices meet at your own relay. Enter its address." else "Your devices meet at the SendCopy relay.", Modifier.padding(top = 12.dp, bottom = 32.dp), MaterialTheme.typography.bodyLarge, TextAlign.Center)
        if (isOwn) ServerField(model)
        Hint(message?.text.orEmpty(), Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 8.dp).heightIn(min = 20.dp))
        MainButton(action ?: "Connect", "connect", isEnabled = action == null, action = model.devices::connect)
        LinkButton(if (isOwn) "Use the SendCopy relay" else "Use my own relay", "changeRelay") { model.devices.useOwnRelay(!isOwn) }
        LinkButton("Not now", "skipWelcome", skip)
    }
}

@Composable
fun ServerField(model: AppModel) = ModelTextField(
    model.devices.serverInput, model.devices::typeServer, "https://relay.example", "server",
    options = KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, KeyboardType.Uri, ImeAction.Go), submit = model.devices::connect,
)

@Composable
private fun Sections(model: AppModel, phone: Phone) {
    val section by model.section.collectAsStateWithLifecycle()
    val action by model.activity.current.collectAsStateWithLifecycle()
    val transfers by model.transfers.state.collectAsStateWithLifecycle()
    val group by model.devices.group.collectAsStateWithLifecycle()
    val requests by model.meetings.requests.collectAsStateWithLifecycle()
    val meeting by model.meetings.state.collectAsStateWithLifecycle()
    val newcomers by model.devices.newcomers.collectAsStateWithLifecycle()
    fun waiting(section: Section) = when (section) {
        Section.Transfers -> transfers.incomingCount
        Section.Devices -> requests.size + newcomers.size
        else -> 0
    }
    var lastTab by rememberSaveable { mutableStateOf(Section.History) }
    if (section != Section.Settings) lastTab = section
    val messages = remember { SnackbarHostState() }
    val window = LocalWindowInfo.current.containerDpSize
    // A bar at the bottom would take most of a phone that is turned.
    val hasRail = window.width >= 600.dp || window.height < 480.dp

    LaunchedEffect(model) {
        // A new message replaces the old one.
        model.activity.message.filterNotNull().collectLatest {
            messages.showSnackbar(it.text)
            model.activity.shown(it)
        }
    }
    // Only a device of a group receives something without the user.
    LaunchedEffect(group is GroupUi.Member) { if (group is GroupUi.Member) phone.askForNotificationsOnce() }
    BackHandler(section != Section.History) { model.show(if (section == Section.Settings) lastTab else Section.History) }

    Surface(Modifier.fillMaxSize().withIds()) {
        val sides = if (hasRail) WindowInsetsSides.Horizontal + WindowInsetsSides.Top else WindowInsetsSides.Horizontal + WindowInsetsSides.Top + WindowInsetsSides.Bottom
        val insets = WindowInsets.safeDrawing.only(sides)
        Row(Modifier.windowInsetsPadding(insets).consumeWindowInsets(insets).imePadding()) {
            if (hasRail) Column(Modifier.width(88.dp).verticalScroll(rememberScrollState()).padding(top = 20.dp), Arrangement.spacedBy(8.dp)) {
                for (entry in Tabs) Tab(entry, entry == section, waiting(entry), Modifier.fillMaxWidth()) { model.show(entry) }
            }
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
                // The space stays, so that nothing jumps.
                Box(Modifier.fillMaxWidth().height(2.dp)) { if (action != null) LinearProgressIndicator(Modifier.fillMaxWidth().testTag("progress"), trackColor = Color.Transparent) }
                AnimatedVisibility(transfers.incomingCount > 0 && section != Section.Transfers) { Banner("${Texts.count(transfers.incomingCount, "item")} waiting", "showIncoming") { model.show(Section.Transfers) } }
                AnimatedVisibility(requests.isNotEmpty() && section != Section.Devices) {
                    Banner(if (requests.size == 1) "A device wants to join" else "${requests.size} devices want to join", "showRequests") { model.show(Section.Devices) }
                }
                AnimatedVisibility(meeting != null && section != Section.Devices && section != Section.Transfers) {
                    Banner("Connecting your devices", "showMeeting") { model.show(if (meeting?.purpose == MeetingPurpose.Transfer) Section.Transfers else Section.Devices) }
                }
                Crossfade(section, Modifier.weight(1f)) {
                    Box(Modifier.fillMaxSize(), Alignment.TopCenter) {
                        when (it) {
                            Section.History -> HistoryScreen(model, phone)
                            Section.Devices -> DevicesScreen(model, phone)
                            Section.Transfers -> TransfersScreen(model, phone)
                            Section.Settings -> SettingsScreen(model, phone) { model.show(lastTab) }
                        }
                    }
                }
                // Below the page and not above it, because a message must not cover a button.
                SnackbarHost(messages) {
                    Surface(Modifier.padding(horizontal = 20.dp, vertical = 10.dp), MaterialTheme.shapes.large, MaterialTheme.colorScheme.inverseSurface) {
                        Text(it.visuals.message, Modifier.padding(horizontal = 18.dp, vertical = 10.dp), style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center)
                    }
                }
                if (!hasRail) {
                    Line(0)
                    Row(Modifier.fillMaxWidth()) { for (entry in Tabs) Tab(entry, entry == section, waiting(entry), Modifier.weight(1f)) { model.show(entry) } }
                }
            }
        }
    }
}

/** Settings are no place to work, so they have only a small button on each page. */
private val Tabs = listOf(Section.History, Section.Devices, Section.Transfers)

@Composable
fun SettingsButton(model: AppModel) {
    val updates by model.updates.state.collectAsStateWithLifecycle()
    val isNew = updates?.available != null
    BadgedBox({ if (isNew) Badge(Modifier.testTag("updateBadge")) }) {
        IconAction(R.drawable.ic_settings, if (isNew) "Settings, a new version is available" else "Settings", "section.Settings", MaterialTheme.colorScheme.primary) { model.show(Section.Settings) }
    }
}

@Composable
private fun Tab(section: Section, isSelected: Boolean, waiting: Int, modifier: Modifier, show: () -> Unit) = Column(
    modifier.selectable(isSelected, role = Role.Tab, onClick = show).testTag("section.$section").padding(vertical = 8.dp), Arrangement.spacedBy(3.dp), Alignment.CenterHorizontally,
) {
    val color = if (isSelected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
    val icon = when (section) {
        Section.History -> R.drawable.ic_history
        Section.Devices -> R.drawable.ic_devices
        Section.Transfers -> R.drawable.ic_transfers
        Section.Settings -> R.drawable.ic_settings
    }
    LimitedText(1.4f) {
        BadgedBox({ if (waiting > 0) Badge { Text("$waiting") } }) { Icon(painterResource(icon), null, Modifier.size(26.dp), color) }
        Text(section.name, color = color, style = MaterialTheme.typography.labelMedium, maxLines = 1)
    }
}

/** The user sees at once that another device waits for an answer. */
@Composable
private fun Banner(text: String, tag: String, show: () -> Unit) = Surface(
    Modifier.padding(horizontal = 20.dp, vertical = 8.dp).widthIn(max = MaxWidth).fillMaxWidth(), MaterialTheme.shapes.large, MaterialTheme.colorScheme.surfaceContainerLow, shadowElevation = 2.dp,
) {
    Row(Modifier.padding(start = 16.dp, end = 12.dp, top = 6.dp, bottom = 6.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        Box(Modifier.size(8.dp).background(MaterialTheme.colorScheme.primary, CircleShape))
        Text(text, Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
        SmallButton("Show", tag, action = show)
    }
}
