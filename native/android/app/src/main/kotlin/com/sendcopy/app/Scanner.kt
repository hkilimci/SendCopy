package com.sendcopy.app

import android.util.Size
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.lifecycle.awaitInstance
import androidx.camera.view.PreviewView
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import java.util.concurrent.Executors

/** Shows the camera until it sees a QR code. SendCopy must already have access to the camera. [found] gets null when the camera does not work. */
@Composable
fun ScanDialog(found: (String?) -> Unit, close: () -> Unit) = Dialog(close, DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
    val context = LocalContext.current
    val owner = LocalLifecycleOwner.current
    // A surface view would lie outside of the window of the dialog and not follow its animation.
    val view = remember { PreviewView(context).apply { implementationMode = PreviewView.ImplementationMode.COMPATIBLE } }
    LaunchedEffect(owner) {
        val code = CompletableDeferred<String>()
        val thread = Executors.newSingleThreadExecutor()
        var cameras: ProcessCameraProvider? = null
        val text = try {
            cameras = ProcessCameraProvider.awaitInstance(context)
            val preview = Preview.Builder().build().apply { surfaceProvider = view.surfaceProvider }
            val pictures = ImageAnalysis.Builder().setResolutionSelector(RESOLUTION).build()
            pictures.setAnalyzer(thread) { picture -> picture.use { read(it) }?.let(code::complete) }
            val selector = if (cameras.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) CameraSelector.DEFAULT_BACK_CAMERA else CameraSelector.DEFAULT_FRONT_CAMERA
            cameras.bindToLifecycle(owner, selector, preview, pictures)
            code.await()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } finally {
            cameras?.unbindAll()
            thread.shutdown()
        }
        found(text)
    }
    Box(Modifier.fillMaxSize().background(Color.Black).withIds().testTag("scanner"), Alignment.BottomCenter) {
        AndroidView({ view }, Modifier.fillMaxSize())
        Column(
            Modifier.fillMaxWidth().background(Color.Black.copy(alpha = 0.6f)).windowInsetsPadding(WindowInsets.safeDrawing).padding(24.dp),
            Arrangement.spacedBy(16.dp), Alignment.CenterHorizontally,
        ) {
            Text("Tap Show QR code on your other device and point the camera at it.", color = Color.White, style = MaterialTheme.typography.bodyLarge, textAlign = TextAlign.Center)
            QuietButton("Cancel", "closeScanner", action = close)
        }
    }
}

/** Enough for a code that fills a small part of the picture, also when it is on a screen. */
private val RESOLUTION = ResolutionSelector.Builder()
    .setResolutionStrategy(ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)).build()

private fun read(picture: ImageProxy): String? {
    // The first plane holds the brightness, and a QR code needs nothing else.
    val plane = picture.planes[0]
    val brightness = ByteArray(plane.buffer.remaining()).also { plane.buffer.get(it) }
    return qrText(brightness, plane.rowStride, picture.width, picture.height)
}

/** The text of the QR code in a picture, or null. A row takes [stride] bytes, which can be more than its [width]. */
internal fun qrText(brightness: ByteArray, stride: Int, width: Int, height: Int): String? = try {
    val source = PlanarYUVLuminanceSource(brightness, stride, height, 0, 0, width, height, false)
    QRCodeReader().decode(BinaryBitmap(HybridBinarizer(source)), mapOf(DecodeHintType.TRY_HARDER to true)).text
} catch (_: ReaderException) {
    null
}
