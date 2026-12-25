package com.sendcopy.session

import com.sendcopy.domain.StoredFile
import java.io.File
import java.io.InputStream

/** Small secrets under the protection of the Android Keystore. */
interface SecretStore {
    fun read(name: String): ByteArray?
    fun write(name: String, value: ByteArray)
    fun remove(name: String)
}

/** The files outside of the app. The calls block, and the session makes them on an IO thread. */
interface PhoneFiles {
    /** Opens a file of another app or of the shared storage. */
    fun open(uri: String): InputStream
    /** Copies [file] into `Downloads/SendCopy`. Android adds a number when [name] is taken. */
    fun publish(file: File, name: String): StoredFile
    /** The image as PNG for the history. Null when it is too large or cannot be read. */
    fun toPng(uri: String): ByteArray?

    /** The text in a picture of the history. Empty when there is none, and null when the phone cannot read any picture now. */
    fun textIn(png: ByteArray): String?
}
