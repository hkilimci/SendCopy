package com.sendcopy.platform

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.os.Build
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import com.sendcopy.domain.AppVersion
import com.sendcopy.presentation.Updater
import com.sendcopy.session.AppRelease
import com.sendcopy.session.SessionException
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

/**
 * Updates the app with the APK of the newest release on GitHub. Only copies from there may use it, because
 * Google Play does not allow an app to update itself.
 *
 * Android accepts the APK only with the key that signed this copy, and never an older version.
 *
 * @param latest the address at which GitHub describes the newest release.
 */
class GitHubUpdater(private val context: Context, versionName: String, private val latest: String) : Updater {
    override val version = checkNotNull(AppVersion.read(versionName)) { "The version $versionName has another form." }
    private val folder = File(context.cacheDir, FOLDER)

    override suspend fun newest(): AppRelease? = withContext(Dispatchers.IO) {
        // From an earlier update.
        folder.listFiles { file -> AppVersion.read(file.nameWithoutExtension).let { it == null || it <= version } }?.forEach(File::delete)
        request(latest, "GitHub cannot be reached. Check the internet connection.") { connection ->
            when (connection.responseCode) {
                HttpURLConnection.HTTP_OK -> AppRelease.read(connection.inputStream.bufferedReader().readText())
                // There is no release yet.
                HttpURLConnection.HTTP_NOT_FOUND -> null
                HttpURLConnection.HTTP_FORBIDDEN, TOO_MANY -> throw SessionException("GitHub accepts no more requests from this network for now. Try again in an hour.")
                else -> throw SessionException("GitHub gave an answer that SendCopy does not understand.")
            }
        }
    }

    override suspend fun install(release: AppRelease, progress: (Float) -> Unit) {
        val apk = File(folder, "${release.version}.apk")
        withContext(Dispatchers.IO) {
            // The user can have refused the installation before.
            if (!apk.isFile || checksum(apk) != release.checksum) download(release, apk) { withContext(Dispatchers.Main) { progress(it) } }
        }
        progress(1f)
        commit(apk)
    }

    private suspend fun download(release: AppRelease, apk: File, progress: suspend (Float) -> Unit) {
        folder.mkdirs()
        val part = File(folder, "download")
        request(release.apk, "The download failed. Try again.") { connection ->
            if (connection.responseCode != HttpURLConnection.HTTP_OK) throw IOException()
            connection.inputStream.use { input ->
                part.outputStream().use { output ->
                    val buffer = ByteArray(BUFFER)
                    var done = 0L
                    var shown = 0L
                    while (true) {
                        coroutineContext.ensureActive()
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                        done += count
                        // Something else than the release would otherwise fill the phone.
                        if (done > release.size) throw IOException()
                        val percent = done * 100 / release.size
                        if (percent > shown && percent < 100) progress(percent / 100f)
                        shown = percent
                    }
                }
            }
        }
        if (checksum(part) != release.checksum || !part.renameTo(apk)) {
            part.delete()
            throw SessionException("The download is damaged. Try again.")
        }
    }

    private suspend fun <T> request(address: String, problem: String, read: suspend (HttpURLConnection) -> T): T {
        val connection = URL(address).openConnection() as HttpURLConnection
        try {
            connection.connectTimeout = PATIENCE
            connection.readTimeout = PATIENCE
            // GitHub needs a name. It says only which program asks.
            connection.setRequestProperty("User-Agent", "SendCopy")
            return read(connection)
        } catch (_: IOException) {
            throw SessionException(problem)
        } finally {
            connection.disconnect()
        }
    }

    private fun checksum(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(BUFFER)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    /** Returns when the user refused the update. When Android installs it, this process ends. */
    private suspend fun commit(apk: File) {
        val installer = context.packageManager.packageInstaller
        val result = CompletableDeferred<Unit>()
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
                    // Android asks whether this app may install apps, or whether the user wants this update.
                    PackageInstaller.STATUS_PENDING_USER_ACTION -> try {
                        val question = IntentCompat.getParcelableExtra(intent, Intent.EXTRA_INTENT, Intent::class.java)
                        context.startActivity(checkNotNull(question).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    } catch (_: Exception) {
                        result.completeExceptionally(SessionException(REFUSED))
                    }
                    PackageInstaller.STATUS_SUCCESS, PackageInstaller.STATUS_FAILURE_ABORTED -> result.complete(Unit)
                    PackageInstaller.STATUS_FAILURE_STORAGE -> result.completeExceptionally(SessionException("The phone has too little free storage for the update."))
                    PackageInstaller.STATUS_FAILURE_INCOMPATIBLE -> result.completeExceptionally(SessionException("The new version does not run on this phone."))
                    else -> result.completeExceptionally(SessionException(REFUSED))
                }
            }
        }
        ContextCompat.registerReceiver(context, receiver, IntentFilter(ACTION), ContextCompat.RECEIVER_NOT_EXPORTED)
        var session: Int? = null
        try {
            withContext(Dispatchers.IO) {
                val parameters = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                parameters.setAppPackageName(context.packageName)
                parameters.setSize(apk.length())
                // Android then asks only the first time.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) parameters.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
                val id = installer.createSession(parameters)
                session = id
                installer.openSession(id).use { open ->
                    open.openWrite("SendCopy", 0, apk.length()).use { output ->
                        apk.inputStream().use { it.copyTo(output) }
                        open.fsync(output)
                    }
                    // Android adds the result to this intent, so it must be mutable.
                    val flags = PendingIntent.FLAG_UPDATE_CURRENT or if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
                    open.commit(PendingIntent.getBroadcast(context, id, Intent(ACTION).setPackage(context.packageName), flags).intentSender)
                }
            }
            result.await()
        } catch (_: IOException) {
            throw SessionException(REFUSED)
        } finally {
            context.unregisterReceiver(receiver)
            // An installation without an answer would otherwise keep its copy of the APK.
            session?.let { id -> runCatching { installer.abandonSession(id) } }
        }
    }

    companion object {
        private const val FOLDER = "updates"
        private const val ACTION = "com.sendcopy.platform.UPDATE_RESULT"
        private const val REFUSED = "Android did not install the new version."
        private const val TOO_MANY = 429
        private const val PATIENCE = 30_000
        private const val BUFFER = 64 * 1024

        /** The version that runs now when [GitHubUpdater] installed it, and null after another kind of update. */
        internal fun installed(context: Context): String? {
            val version = context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: return null
            return version.takeIf { File(File(context.cacheDir, FOLDER), "$it.apk").delete() }
        }
    }
}
