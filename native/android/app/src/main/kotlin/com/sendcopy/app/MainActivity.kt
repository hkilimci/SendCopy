package com.sendcopy.app

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.edit
import androidx.core.net.toUri
import com.sendcopy.domain.StoredFile
import com.sendcopy.platform.CodeListener
import com.sendcopy.platform.Host
import com.sendcopy.platform.PhoneNotifications
import com.sendcopy.platform.ShareMenu
import com.sendcopy.presentation.AppModel
import com.sendcopy.presentation.Section
import kotlinx.coroutines.flow.MutableStateFlow

/** The only window. It also receives what other apps share, and stays open until the user has chosen a device. */
class MainActivity : ComponentActivity(), Phone {
    private val host by lazy { Host.get(this) }
    private val menu by lazy { ShareMenu(applicationContext) }
    /** The device that gets the picked files. Null asks the user. */
    private var pickedFor: String? = null

    private val picker = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        val peer = pickedFor
        if (uris.isNotEmpty()) withModel {
            it.send.begin(menu.files(uris))
            if (peer != null) it.send.sendTo(peer)
        }
    }
    private val pairing = registerForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { host.codeAccess.update() }
    private val permission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { updateNotifications() }

    override val hasNotifications = MutableStateFlow(true)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        pickedFor = savedInstanceState?.getString(PICKED_FOR)
        // Otherwise the same content would come again when the phone is turned.
        if (savedInstanceState == null) receive(intent)
        setContent { StartScreen(host, this) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receive(intent)
    }

    override fun onResume() {
        super.onResume()
        updateNotifications()
        host.codeAccess.update()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) withModel { it.history.noticeClipboard() }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putString(PICKED_FOR, pickedFor)
    }

    override fun pickFiles(peerId: String?) {
        pickedFor = peerId
        start("This phone has no app to choose files.") { picker.launch(arrayOf("*/*")) }
    }

    override fun open(file: StoredFile) = start("No app on this phone can open ${file.name}.") {
        val uri = file.uri.toUri()
        startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, contentResolver.getType(uri)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
    }

    override fun askForNotificationsOnce() {
        val settings = getSharedPreferences("app", MODE_PRIVATE)
        val missing = PhoneNotifications.missingPermission(this) ?: return
        if (settings.getBoolean(ASKED, false)) return
        settings.edit { putBoolean(ASKED, true) }
        permission.launch(missing)
    }

    // After a refusal Android does not show its question again, but the settings always work.
    override fun openNotificationSettings() = start(NO_SETTINGS) {
        startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
    }

    override fun openAppSettings() = start(NO_SETTINGS) {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
    }

    override fun openCodeAccess() = start(NO_SETTINGS) {
        val list = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
        val page = if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) list else Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
            .putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, CodeListener.component(this).flattenToString())
        // Some phones have only the list of all apps.
        try { startActivity(page) } catch (_: ActivityNotFoundException) { startActivity(list) }
    }

    override fun pairComputer() {
        // Older versions of Android do not ask for it, and the page does not offer it there.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM) return
        host.codeAccess.pair({ pairing.launch(IntentSenderRequest.Builder(it).build()) }) { problem -> withModel { it.activity.note(problem) } }
    }

    override fun openPrivacyPolicy() = start("Open $PRIVACY_POLICY in a browser.") { startActivity(Intent(Intent.ACTION_VIEW, PRIVACY_POLICY.toUri())) }

    private fun receive(intent: Intent) {
        // The list of recent apps starts an app with its old intent.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        withModel { model ->
            Section.entries.find { it.name == intent.getStringExtra(PhoneNotifications.EXTRA_SECTION) }?.let(model::show)
            menu.read(intent)?.let(model.send::begin)
        }
    }

    private fun updateNotifications() {
        hasNotifications.value = host.areNotificationsAllowed
    }

    /** Continues when the phone is turned, because the next activity does not receive the content again. */
    private fun withModel(action: suspend (AppModel) -> Unit) = host.withModel(action)

    private fun start(problem: String, action: () -> Unit) {
        try {
            action()
        } catch (_: ActivityNotFoundException) {
            withModel { it.activity.note(problem) }
        } catch (_: SecurityException) {
            withModel { it.activity.note(problem) }
        }
    }

    private companion object {
        const val PICKED_FOR = "pickedFor"
        const val ASKED = "askedForNotifications"
        const val NO_SETTINGS = "Open the settings of the phone, and look for SendCopy."
        /** `landing/privacy.html`. Google Play needs a link to it in the app. */
        const val PRIVACY_POLICY = "https://hkilimci.github.io/SendCopy/privacy.html"
    }
}
