package com.sendcopy.session

import com.sendcopy.domain.AppVersion
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** A published version of the app for phones. [checksum] is the SHA-256 of the APK in lowercase hexadecimal digits. */
data class AppRelease(val version: AppVersion, val apk: String, val size: Long, val checksum: String) {
    @Serializable
    private class Answer(
        @SerialName("tag_name") val tag: String,
        val draft: Boolean,
        val prerelease: Boolean,
        val assets: List<Asset>,
    )

    @Serializable
    private class Asset(val name: String, val size: Long, val digest: String? = null, @SerialName("browser_download_url") val link: String)

    companion object {
        private val json = Json { ignoreUnknownKeys = true }
        private val DIGEST = Regex("sha256:([0-9a-f]{64})")

        /** Reads the answer of GitHub. Null when the release has nothing for phones. */
        fun read(text: String): AppRelease? {
            val answer = try {
                json.decodeFromString<Answer>(text)
            } catch (_: IllegalArgumentException) {
                throw SessionException("GitHub gave an answer that SendCopy does not understand.")
            }
            if (answer.draft || answer.prerelease) return null
            val version = AppVersion.read(answer.tag) ?: return null
            val asset = answer.assets.find { it.name.endsWith("-android.apk") } ?: return null
            val checksum = DIGEST.matchEntire(asset.digest.orEmpty().lowercase())?.groupValues?.get(1) ?: return null
            return AppRelease(version, asset.link, asset.size, checksum)
        }
    }
}
