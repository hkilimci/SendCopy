package com.sendcopy.domain

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class AppVersionTest {
    @Test
    fun `Versions are compared by number`() {
        val versions = listOf("1.0.0", "1.0.1", "1.2.0", "v1.10.0", "2.0.0").map { AppVersion.read(it)!! }
        assertEquals(versions, versions.reversed().sorted())
        assertEquals("1.10.0", versions[3].toString())
        assertEquals(AppVersion.read("1.2.3"), AppVersion.read("v1.2.3"))
    }

    @Test
    fun `Other tags are not versions`() {
        for (text in listOf("", "v", "1.0", "1.0.0-beta", "1..0", "1.0.0.1", "-1.0.0", "1.0.99999999999", "nightly")) assertNull(AppVersion.read(text), text)
    }
}
