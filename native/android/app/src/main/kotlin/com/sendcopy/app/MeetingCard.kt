package com.sendcopy.app

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.keepScreenOn
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import com.sendcopy.domain.MeetingStage
import com.sendcopy.presentation.MeetingUi
import com.sendcopy.presentation.MeetingsModel

/** What the user has to do while this phone and another device get to know each other. */
@Composable
fun MeetingSteps(meeting: MeetingUi, meetings: MeetingsModel) = Column(Modifier.fillMaxWidth().keepScreenOn().testTag("meeting.${meeting.stage}"), Arrangement.spacedBy(12.dp)) {
    val canEnter by meetings.canEnterNumber.collectAsStateWithLifecycle()
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (meeting.stage == MeetingStage.ShowNumber) LimitedText(1.4f) { Text(meeting.title, Modifier.testTag("meetingNumber"), style = MaterialTheme.typography.displaySmall) }
        else UserText(meeting.title, style = MaterialTheme.typography.titleLarge, maxLines = 6)
        meeting.text?.let { Hint(it) }
    }
    val cancel: @Composable (Modifier) -> Unit = { QuietButton("Cancel", "cancelMeeting", it, action = meetings::cancel) }
    when (meeting.stage) {
        MeetingStage.EnterNumber -> {
            ModelTextField(
                meetings.numberInput, meetings::typeNumber, "Six digits", "numberInput",
                options = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Go), submit = meetings::enterNumber,
            )
            Answers(cancel) { MainButton("Continue", "enterNumber", it, canEnter, meetings::enterNumber) }
        }
        MeetingStage.Confirm -> Answers({ QuietButton("No", "denyNumber", it, action = meetings::cancel) }, { MainButton("Yes", "confirmNumber", it, action = meetings::confirm) })
        else -> {
            if (meeting.stage != MeetingStage.ShowNumber) LinearProgressIndicator(Modifier.fillMaxWidth())
            if (meeting.canCancel) cancel(Modifier)
        }
    }
}

/** A device that entered the words of the group. */
@Composable
fun JoinRequest(request: String, isIdle: Boolean, meetings: MeetingsModel) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text("A new device wants to join your group", style = MaterialTheme.typography.titleLarge)
        Hint("Open this only if you are adding a device now.")
    }
    Answers(
        { QuietButton("Decline", "declineRequest", it, isIdle) { meetings.decline(request) } },
        { MainButton("Open", "openRequest", it, isIdle) { meetings.open(request) } },
    )
}

/** A QR code for the camera of another device. A scanner needs dark modules on a light ground, also in the dark appearance. */
@Composable
fun QrCode(text: String, description: String) = Image(
    remember(text) { qrCode(text) }, description,
    Modifier.keepScreenOn().widthIn(max = 280.dp).fillMaxWidth().aspectRatio(1f).background(Color.White, MaterialTheme.shapes.medium).padding(16.dp).testTag("qrCode"), filterQuality = FilterQuality.None,
)

/** One pixel for each module. */
private fun qrCode(text: String): ImageBitmap {
    val modules = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, 0, 0, mapOf(EncodeHintType.MARGIN to 0, EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M))
    val pixels = IntArray(modules.width * modules.height) { if (modules[it % modules.width, it / modules.width]) 0xFF000000.toInt() else 0xFFFFFFFF.toInt() }
    return Bitmap.createBitmap(pixels, modules.width, modules.height, Bitmap.Config.ARGB_8888).asImageBitmap()
}
