package com.sendcopy.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.AutoSendModel

/** The page of the setting "Send verification codes". Its steps appear when the user has agreed. */
@Composable
fun CodesScreen(model: AppModel, phone: Phone, close: () -> Unit) {
    val codes = model.autoSend
    val state by codes.state.collectAsStateWithLifecycle()
    val access by codes.access.collectAsStateWithLifecycle()
    val asks by codes.asks.collectAsStateWithLifecycle()
    val answers by codes.answers.collectAsStateWithLifecycle()
    // The answers come below the button, and that can be below the end of the screen.
    val answersView = remember { BringIntoViewRequester() }
    LaunchedEffect(answers) {
        withFrameNanos {}
        if (answers.isNotEmpty()) answersView.bringIntoView()
    }
    BackHandler(onBack = close)
    if (asks) Disclosure(codes::agree)
    Page("codes", "Codes", { LinkButton("Back", "closeCodes", close) }) {
        Group(footer = AutoSendModel.HELP) { SwitchCell("Send verification codes", "sendCodes", state.isOn, codes::turn) }
        if (!state.isOn) return@Page
        Group("Computers") {
            state.computers.forEachIndexed { i, computer ->
                if (i > 0) Line()
                SwitchCell(computer.name, "computer", computer.isChosen, { codes.choose(computer.id, it) }, computer.detail)
            }
            state.hint?.let { Inset { Hint(it) } }
        }
        if (access.needsPairing) Group("Bluetooth", AutoSendModel.PAIRING_HELP) {
            if (access.isPaired) Done("Paired with a computer", "isPaired")
            else ActionCell("Choose the computer", "pairComputer", action = phone::pairComputer)
        }
        Group("Notifications", if (access.canRead) null else AutoSendModel.ACCESS_HELP) {
            if (access.canRead) Done("SendCopy can read notifications", "canRead")
            else {
                LinkCell("Allow SendCopy to read notifications", "allowReading", phone::openCodeAccess)
                Line()
                LinkCell("App info", "appInfo", phone::openAppSettings)
            }
        }
        Group("Test", AutoSendModel.TEST_HELP) {
            ActionCell("Send a test code", "testCode", state.canTest, action = codes::test)
            Column(Modifier.bringIntoViewRequester(answersView)) {
                for (answer in answers) {
                    Line()
                    Cell { Text(answer, Modifier.testTag("testAnswer")) }
                }
            }
        }
    }
}

/** A step that needs nothing more. */
@Composable
private fun Done(text: String, tag: String) = Cell(Modifier.testTag(tag)) {
    Text(text, Modifier.weight(1f))
    Icon(painterResource(R.drawable.ic_check), null, tint = MaterialTheme.colorScheme.tertiary)
}

/** Google Play wants this before the access, and so does the user. */
@Composable
private fun Disclosure(agree: (Boolean) -> Unit) = AlertDialog(
    { agree(false) }, confirmButton = { LinkButton("Agree", "agreeCodes") { agree(true) } }, modifier = Modifier.withIds(),
    dismissButton = { LinkButton("Not now", "refuseCodes") { agree(false) } }, shape = MaterialTheme.shapes.large,
    containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
    title = { Text("Send verification codes?", style = MaterialTheme.typography.titleLarge) },
    text = { Column(Modifier.verticalScroll(rememberScrollState())) { Hint(AutoSendModel.DISCLOSURE, style = MaterialTheme.typography.bodyLarge) } },
)
