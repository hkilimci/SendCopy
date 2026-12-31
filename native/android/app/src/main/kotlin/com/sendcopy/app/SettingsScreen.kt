package com.sendcopy.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.AutoSendModel
import com.sendcopy.presentation.SettingsModel
import com.sendcopy.presentation.Texts
import com.sendcopy.presentation.UpdateStatus
import com.sendcopy.session.Appearance

@Composable
fun SettingsScreen(model: AppModel, phone: Phone, close: () -> Unit) {
    val action by model.activity.current.collectAsStateWithLifecycle()
    val settings by model.settings.state.collectAsStateWithLifecycle()
    val canRename by model.settings.canRename.collectAsStateWithLifecycle()
    val hasNotifications by phone.hasNotifications.collectAsStateWithLifecycle()
    val codes by model.autoSend.state.collectAsStateWithLifecycle()
    var showsCodes by rememberSaveable { mutableStateOf(false) }
    if (showsCodes) return CodesScreen(model, phone) { showsCodes = false }
    var isChoosingDays by remember { mutableStateOf(false) }
    var isChoosingAppearance by remember { mutableStateOf(false) }
    if (isChoosingDays) ChoiceDialog("Keep items for", SettingsModel.KEEP_CHOICES, settings.keepDays, Texts::keepDays, { "keep.$it" }, model.settings::keepDays) { isChoosingDays = false }
    if (isChoosingAppearance) ChoiceDialog("Appearance", Appearance.entries, settings.appearance, { it.name }, { "appearance.$it" }, model.settings::appearance) { isChoosingAppearance = false }
    Page("settings", "Settings", { LinkButton("Done", "closeSettings", close) }) {
        Group("Name of this phone", "Your other devices see this name.") {
            Inset {
                ModelTextField(
                    model.settings.nameInput, model.settings::typeName, "Name of the phone", "deviceName",
                    options = KeyboardOptions(KeyboardCapitalization.Words, imeAction = ImeAction.Done), submit = { if (canRename) model.settings.rename() },
                )
                if (canRename) QuietButton("Save", "rename", isEnabled = action == null, action = model.settings::rename)
            }
        }
        Relay(model, action == null)
        Traffic(model)
        Group("Clipboard", SettingsModel.SHARE_HELP) {
            SwitchCell("Send copied text to my group", "shareCopies", settings.sharesCopies, model.settings::shareCopies)
            Line()
            SwitchCell("Copy received items", "copyReceived", settings.copiesReceived, model.settings::copyReceived)
        }
        Group(footer = AutoSendModel.HELP) { ValueCell("Send verification codes", codes.summary, "codes") { showsCodes = true } }
        Group(footer = "Your devices can send to this phone at any time. This uses more battery.") {
            SwitchCell("Stay reachable", "stayReachable", settings.staysReachable, model.settings::stayReachable)
            // Some phones end apps in the background.
            if (settings.staysReachable) {
                Line()
                LinkCell("Battery settings", "battery", phone::openAppSettings)
            }
        }
        if (!hasNotifications) Group(footer = "Without them you do not see incoming files while SendCopy is closed.") {
            LinkCell("Turn on notifications", "notifications", phone::openNotificationSettings)
        }
        Group { ValueCell("Appearance", settings.appearance.name, "appearance") { isChoosingAppearance = true } }
        Group("History", "Up to 500 items or 32 MB. Pinned items stay.") { ValueCell("Keep for", Texts.keepDays(settings.keepDays), "keep") { isChoosingDays = true } }
        Updates(model)
        Group { LinkCell("Privacy policy", "privacy", phone::openPrivacyPolicy) }
        Column(Modifier.padding(horizontal = 16.dp), Arrangement.spacedBy(8.dp)) {
            Hint(SettingsModel.PRIVACY, style = MaterialTheme.typography.bodySmall)
            Hint("Version ${BuildConfig.VERSION_NAME}", style = MaterialTheme.typography.bodySmall)
        }
    }
}

@Composable
private fun Relay(model: AppModel, isIdle: Boolean) {
    val connection by model.devices.connection.collectAsStateWithLifecycle()
    val name by model.devices.relayName.collectAsStateWithLifecycle()
    val isOwn by model.devices.usesOwnRelay.collectAsStateWithLifecycle()
    Group("Relay", if (connection.isWanted) "Disconnect to choose another relay." else "Your devices must use the same relay.") {
        if (connection.isWanted) {
            Cell {
                Column(Modifier.weight(1f)) {
                    UserText(name)
                    Hint(connection.text, Modifier.testTag("connection"), MaterialTheme.typography.bodySmall)
                }
                if (connection.isOnline) Icon(painterResource(R.drawable.ic_check), null, tint = MaterialTheme.colorScheme.tertiary)
            }
            Line()
            ActionCell("Disconnect", "disconnect", isIdle, isDangerous = true, action = model.devices::disconnect)
        } else {
            Column(Modifier.selectableGroup()) {
                Choice("SendCopy", "relay.SendCopy", !isOwn, Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) { model.devices.useOwnRelay(false) }
                Line()
                Choice("My own relay", "relay.own", isOwn, Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) { model.devices.useOwnRelay(true) }
            }
            Inset {
                if (isOwn) ServerField(model)
                MainButton("Connect", "connect", isEnabled = isIdle, action = model.devices::connect)
            }
        }
    }
}

@Composable
private fun Traffic(model: AppModel) {
    val connection by model.devices.connection.collectAsStateWithLifecycle()
    val traffic by model.settings.traffic.collectAsStateWithLifecycle()
    LaunchedEffect(connection.isOnline) { if (connection.isOnline) model.settings.refreshTraffic() }
    val shown = traffic ?: return
    Group("Relay traffic this month", shown.help) {
        Inset {
            Row(Modifier.fillMaxWidth().testTag("traffic.group")) {
                Text("Your group", Modifier.weight(1f))
                Hint(shown.group, style = MaterialTheme.typography.bodyLarge)
            }
            LinearProgressIndicator({ shown.share }, Modifier.fillMaxWidth())
        }
    }
}

/** Nothing in a copy that Google Play updates. */
@Composable
private fun Updates(model: AppModel) {
    val updates by model.updates.state.collectAsStateWithLifecycle()
    val shown = updates ?: return
    val status = shown.status
    val help = when (status) {
        UpdateStatus.Idle -> "SendCopy looks on GitHub when it starts, and then once a day."
        UpdateStatus.Checking -> "Checking…"
        UpdateStatus.Current -> "This is the newest version."
        is UpdateStatus.Failed -> status.message
        is UpdateStatus.Downloading -> "Downloading, ${status.percent}% of ${shown.size}."
        UpdateStatus.Installing -> "Android installs the new version. SendCopy closes for it."
    }
    Group("Updates", help) {
        SwitchCell("Check automatically", "checkUpdates", shown.isAutomatic, model.updates::checkAutomatically)
        Line()
        if (shown.available == null) LinkCell("Check now", "checkNow", model.updates::check)
        else Inset {
            Text("Version ${shown.available} is available", Modifier.testTag("update"))
            if (status is UpdateStatus.Downloading) {
                LinearProgressIndicator({ status.percent / 100f }, Modifier.fillMaxWidth())
                QuietButton("Cancel", "cancelUpdate", action = model.updates::cancel)
            } else MainButton("Install", "installUpdate", action = model.updates::install)
        }
    }
}

/** A line that shows a value and lets the user choose another one. */
@Composable
private fun ValueCell(text: String, value: String, tag: String, choose: () -> Unit) = Cell(Modifier.testTag(tag), choose) {
    val hint = @Composable { Hint(value, style = MaterialTheme.typography.bodyLarge) }
    if (isTight) Column(Modifier.weight(1f)) {
        Text(text)
        hint()
    } else {
        Text(text, Modifier.weight(1f))
        hint()
    }
}
