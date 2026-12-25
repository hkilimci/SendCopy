package com.sendcopy.session

import com.sendcopy.domain.AppVersion
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull

class AppReleaseTest {
    private val checksum = "ab".repeat(32)

    private fun answer(
        tag: String = "v1.1.0", isTest: Boolean = false, name: String = "SendCopy-1.1.0-android.apk", digest: String = "\"sha256:$checksum\"",
    ) = """{"tag_name":"$tag","draft":false,"prerelease":$isTest,"author":{"id":1},"assets":[
        {"name":"SendCopy-1.1.0-macos-arm64.dmg","size":9,"digest":"sha256:$checksum","browser_download_url":"https://example.com/a.dmg"},
        {"name":"$name","size":7,"digest":$digest,"browser_download_url":"https://example.com/a.apk"}]}"""

    @Test
    fun `The APK of a release is found`() {
        val release = AppRelease(AppVersion.read("1.1.0")!!, "https://example.com/a.apk", 7, checksum)
        assertEquals(release, AppRelease.read(answer()))
        assertEquals(release, AppRelease.read(answer(digest = "\"sha256:${checksum.uppercase()}\"")))
    }

    @Test
    fun `A release without an APK that can be checked for phones is ignored`() {
        for (text in listOf(answer(tag = "nightly"), answer(isTest = true), answer(name = "a.exe"), answer(digest = "null"), answer(digest = "\"sha256:12\"")))
            assertNull(AppRelease.read(text), text)
    }

    @Test
    fun `Another answer is a problem`() {
        for (text in listOf("", "[]", "{}", "<html>")) assertFailsWith<SessionException>(text) { AppRelease.read(text) }
    }
}
