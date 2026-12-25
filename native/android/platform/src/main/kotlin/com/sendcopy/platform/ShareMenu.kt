package com.sendcopy.platform

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.content.IntentCompat
import com.sendcopy.domain.SharedContent
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** What another app gave SendCopy in the share menu, and what the user chose in the file picker. */
class ShareMenu(context: Context) {
    private val storage = SharedStorage(context)

    /** Null when the intent does not share anything. */
    suspend fun read(intent: Intent): SharedContent? {
        val uris = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java))
            Intent.ACTION_SEND_MULTIPLE -> IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
            else -> return null
        }
        return files(uris).copy(text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString(), html = intent.getStringExtra(Intent.EXTRA_HTML_TEXT))
    }

    suspend fun files(uris: List<Uri>) = SharedContent(files = withContext(Dispatchers.IO) { uris.distinct().mapNotNull(storage::describe) })
}
