package com.sendcopy.platform

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import com.google.android.gms.tasks.Tasks
import com.google.mlkit.common.MlKitException
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.latin.TextRecognizerOptions
import com.sendcopy.domain.PictureParts
import com.sendcopy.domain.PngImage
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.ExecutionException

/** Reads the text in pictures on the phone itself. Google Play services hold the model, and load it when it is missing. */
internal object PictureText {
    private val reader by lazy { TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS) }

    /** Blocks. Empty when the picture has no text, and null when Google Play services cannot read any picture now. */
    fun read(png: ByteArray): String? {
        if (!PngImage.isSafe(png)) return ""
        return try {
            val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(png))) { decoder, _, _ -> decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE }
            PictureParts.join(PictureParts.starts(bitmap.height).flatMap { y -> PictureParts.starts(bitmap.width).map { x -> read(bitmap, x, y) } })
        } catch (error: ExecutionException) {
            // Missing or old Google Play services, or a model that is still on its way. Any other problem belongs to this picture.
            if ((error.cause as? MlKitException)?.errorCode in listOf(MlKitException.UNAVAILABLE, MlKitException.NOT_FOUND)) null else ""
        } catch (_: IOException) {
            ""
        } catch (_: OutOfMemoryError) {
            // One picture can need more than a small phone gives. The app itself has enough again after this.
            ""
        }
    }

    private fun read(picture: Bitmap, x: Int, y: Int): String {
        val part = Bitmap.createBitmap(picture, x, y, minOf(PictureParts.SIDE, picture.width - x), minOf(PictureParts.SIDE, picture.height - y))
        return Tasks.await(reader.process(InputImage.fromBitmap(part, 0))).text
    }
}
