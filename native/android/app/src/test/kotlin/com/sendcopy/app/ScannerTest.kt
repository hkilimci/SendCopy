package com.sendcopy.app

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class ScannerTest {
    private val width = 1280
    private val height = 720
    /** Cameras often add unused bytes to each row, but not to the last one. */
    private val stride = 1344

    @Test
    fun `reads a code that is turned and small`() {
        // As long as a code of a group, with its words and its keys.
        val code = "SENDCOPY1:" + "Ab9_".repeat(46)
        assertEquals(code, qrText(picture(code, side = 260, isTurned = true), stride, width, height))
    }

    @Test
    fun `a picture without a code has no text`() {
        assertNull(qrText(ByteArray(stride * height) { (it * 31 % 251).toByte() }, stride, width, height))
        assertNull(qrText(ByteArray(stride * height), stride, width, height))
    }

    private fun picture(text: String, side: Int, isTurned: Boolean): ByteArray {
        val code = QRCodeWriter().encode(text, BarcodeFormat.QR_CODE, side, side, mapOf(EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M))
        val brightness = ByteArray(stride * (height - 1) + width) { 90 }
        for (y in 0 until side) for (x in 0 until side) {
            val isDark = if (isTurned) code[y, side - 1 - x] else code[x, y]
            brightness[(y + 200) * stride + x + 500] = if (isDark) 40 else 210.toByte()
        }
        return brightness
    }
}
