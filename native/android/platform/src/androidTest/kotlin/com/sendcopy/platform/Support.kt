package com.sendcopy.platform

import android.app.Activity
import android.app.Instrumentation
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.MediaStore
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** Any screen of the app. */
class TestActivity : Activity()

/** An app that does not answer as Android expects. */
class BrokenProvider : ContentProvider() {
    override fun onCreate() = true
    override fun getType(uri: Uri): String = throw IllegalStateException("broken")
    override fun query(uri: Uri, columns: Array<String>?, where: String?, values: Array<String>?, order: String?) = throw IllegalStateException("broken")
    override fun openAssetFile(uri: Uri, mode: String) = throw IllegalStateException("broken")
    override fun insert(uri: Uri, values: ContentValues?) = null
    override fun delete(uri: Uri, where: String?, values: Array<String>?) = 0
    override fun update(uri: Uri, content: ContentValues?, where: String?, values: Array<String>?) = 0
}

val instrumentation: Instrumentation get() = InstrumentationRegistry.getInstrumentation()
val context: Context get() = instrumentation.targetContext

fun openActivity(): Activity = instrumentation.startActivitySync(Intent(context, TestActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)).also {
    // The clipboard can be read only with the focus.
    waitFor("focus") { it.hasWindowFocus() }
}

fun close(activity: Activity) = instrumentation.runOnMainSync(activity::finish)

/** Runs on the main thread, like the screens. */
fun <T> onMain(action: suspend () -> T): T = runBlocking { withContext(Dispatchers.Main) { action() } }

/** An emulator without hardware acceleration is slow. */
fun waitFor(what: String, condition: () -> Boolean) = onMain {
    withTimeoutOrNull(60_000) { while (!condition()) delay(50) } ?: throw AssertionError("Did not happen: $what")
}

/** A file of the shared storage, as another app shares it. */
fun sharedFile(name: String, type: String, content: ByteArray): Uri {
    val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, ContentValues().apply {
        put(MediaStore.MediaColumns.DISPLAY_NAME, name)
        put(MediaStore.MediaColumns.MIME_TYPE, type)
        put(MediaStore.MediaColumns.IS_PENDING, 1)
    })!!
    context.contentResolver.openOutputStream(uri)!!.use { it.write(content) }
    // Android reads the size of the file now.
    context.contentResolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
    return uri
}

fun read(uri: Uri): ByteArray = context.contentResolver.openInputStream(uri)!!.use { it.readBytes() }
