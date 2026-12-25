package com.sendcopy.domain

import java.nio.ByteBuffer

/** Limits for images. The data can come from another device, and a small file can declare a huge image. */
object PngImage {
    const val MAX_SIDE = 8192
    const val MAX_PIXELS = 16_000_000

    private val header = byteArrayOf(0x89.toByte(), 'P'.code.toByte(), 'N'.code.toByte(), 'G'.code.toByte(), 13, 10, 26, 10)

    fun isAcceptable(width: Long, height: Long) = width in 1..MAX_SIDE && height in 1..MAX_SIDE && width * height <= MAX_PIXELS

    /** Reads the declared size without decoding the image. False when this is no PNG or when it is too large. */
    fun isSafe(data: ByteArray): Boolean {
        if (data.size < 24 || !data.copyOf(header.size).contentEquals(header)) return false
        val size = ByteBuffer.wrap(data)
        return isAcceptable(size.getInt(16).toUInt().toLong(), size.getInt(20).toUInt().toLong())
    }
}
