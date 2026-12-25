package com.sendcopy.platform

import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.net.toUri
import com.sendcopy.domain.PngImage
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.StoredFile
import com.sendcopy.session.PhoneFiles
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream

/** Files of other apps, and the folder `Downloads/SendCopy`. The calls block. */
class SharedStorage(private val context: Context) : PhoneFiles {
    private val resolver: ContentResolver = context.contentResolver

    override fun open(uri: String): InputStream {
        val address = uri.toUri()
        if (!isForeign(address)) throw FileNotFoundException("This is not a shared file.")
        val stream = try {
            resolver.openInputStream(address)
        } catch (error: SecurityException) {
            throw error
        } catch (error: RuntimeException) {
            throw IOException("The other app has a problem.", error)
        }
        return stream ?: throw FileNotFoundException("The other app does not give the file.")
    }

    override fun publish(file: File, name: String): StoredFile {
        // Android tries only some numbers for a name that is taken. The time makes it unique.
        val uniqueName = "${System.currentTimeMillis()} $name"
        val uri = create(name) ?: create(uniqueName) ?: throw IOException("Android does not save $name in Downloads.")
        try {
            val output = resolver.openFileDescriptor(uri, "w") ?: throw IOException("Android does not save $name in Downloads.")
            ParcelFileDescriptor.AutoCloseOutputStream(output).use { target ->
                file.inputStream().use { it.copyTo(target) }
                // The private copy is deleted after this, so the new one must survive a power cut.
                target.fd.sync()
            }
            // Other apps see the file only when it is complete. Newer versions of Android check the name here, and Android 10 when the file is created.
            if (!complete(uri, null) && !complete(uri, uniqueName)) throw IOException("Android does not save $name in Downloads.")
            return StoredFile(uri.toString(), nameOf(uri) ?: name)
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw error as? IOException ?: IOException("$name could not be saved in Downloads.", error)
        }
    }

    override fun textIn(png: ByteArray): String? = PictureText.read(png)

    override fun toPng(uri: String): ByteArray? = try {
        val source = ImageDecoder.createSource(resolver, uri.toUri().also { if (!isForeign(it)) return null })
        val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            // Refused before its memory is used.
            if (!PngImage.isAcceptable(info.size.width.toLong(), info.size.height.toLong())) throw TooLarge()
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        }
        ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    } catch (_: IOException) {
        null
    } catch (_: RuntimeException) {
        // Too large, no longer allowed, or a problem of the other app.
        null
    } catch (_: OutOfMemoryError) {
        // One picture can need more than a small phone gives. The app itself has enough again after this.
        null
    }

    /**
     * Asks the other app for name, type and size of a file. Null when the address is not one of
     * another app. Some apps and a new file in Downloads say 0 for a size that they do not know.
     */
    fun describe(uri: Uri): SharedFile? {
        if (!isForeign(uri)) return null
        val type = attempt { resolver.getType(uri) }
        val (name, size) = attempt {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { row ->
                if (!row.moveToFirst()) return@use null
                val nameColumn = row.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeColumn = row.getColumnIndex(OpenableColumns.SIZE)
                Pair(if (nameColumn < 0) null else row.getString(nameColumn), if (sizeColumn < 0 || row.isNull(sizeColumn)) null else row.getLong(sizeColumn))
            }
        } ?: Pair(null, null)
        return SharedFile(uri.toString(), name?.ifBlank { null } ?: fallbackName(type), type, size?.takeIf { it > 0 })
    }

    /**
     * Another app can also share an address that points into SendCopy. Then SendCopy would send its
     * own private files, so only addresses of other apps are accepted.
     */
    private fun isForeign(uri: Uri): Boolean {
        // "0@app" is the same address with a user number.
        val authority = uri.authority?.substringAfterLast('@') ?: return false
        return uri.scheme == ContentResolver.SCHEME_CONTENT && authority != context.packageName && !authority.startsWith(context.packageName + ".")
    }

    private fun create(name: String): Uri? = attempt {
        resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            // With another type Android adds a second extension.
            put(MediaStore.MediaColumns.MIME_TYPE, MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: UNKNOWN_TYPE)
            put(MediaStore.MediaColumns.RELATIVE_PATH, FOLDER)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        })
    }

    private fun complete(uri: Uri, newName: String?): Boolean = attempt {
        resolver.update(uri, ContentValues().apply {
            put(MediaStore.MediaColumns.IS_PENDING, 0)
            if (newName != null) put(MediaStore.MediaColumns.DISPLAY_NAME, newName)
        }, null, null) > 0
    } ?: false

    private fun nameOf(uri: Uri): String? =
        resolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }

    private fun fallbackName(type: String?) = MimeTypeMap.getSingleton().getExtensionFromMimeType(type)?.let { "Shared file.$it" } ?: "Shared file"

    /** Another app answers these calls, and it can fail in any way. */
    private fun <T> attempt(call: () -> T?): T? = try {
        call()
    } catch (_: RuntimeException) {
        null
    }

    private class TooLarge : RuntimeException()

    private companion object {
        val FOLDER = "${Environment.DIRECTORY_DOWNLOADS}/SendCopy"
        const val UNKNOWN_TYPE = "application/octet-stream"
    }
}
