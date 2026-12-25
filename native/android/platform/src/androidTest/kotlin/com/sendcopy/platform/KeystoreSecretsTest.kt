package com.sendcopy.platform

import java.io.File
import java.io.IOException
import java.security.KeyStore
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull

class KeystoreSecretsTest {
    private val folder = File(context.cacheDir, "secrets-${System.nanoTime()}")
    private val alias = folder.name
    private fun open() = KeystoreSecrets(folder, alias)
    private fun deleteKey() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(alias)

    @AfterTest
    fun clean() {
        deleteKey()
        folder.deleteRecursively()
    }

    @Test
    fun secretSurvivesARestartAndIsNotReadableOnTheDisk() {
        assertNull(open().read("pairing:https://relay.example/a?b"))
        open().write("pairing:https://relay.example/a?b", "one two".encodeToByteArray())
        open().write("pairing:https://relay.example/a?b", "three four".encodeToByteArray())
        assertEquals("three four", open().read("pairing:https://relay.example/a?b")?.decodeToString())
        val file = folder.listFiles()!!.single()
        assertFalse("three" in file.readBytes().decodeToString() || "relay" in file.name)
        open().remove("pairing:https://relay.example/a?b")
        open().remove("never saved")
        assertNull(open().read("pairing:https://relay.example/a?b"))
    }

    @Test
    fun changedOrExchangedSecretsAreRefused() {
        open().write("a", byteArrayOf(1))
        val a = folder.listFiles()!!.single()
        open().write("b", byteArrayOf(2))
        val b = folder.listFiles()!!.single { it != a }
        a.copyTo(b, overwrite = true)
        assertFailsWith<IOException> { open().read("b") }
        assertContentEquals(byteArrayOf(1), open().read("a"))
        a.writeBytes(a.readBytes().also { it[it.size - 1]++ })
        assertFailsWith<IOException> { open().read("a") }
        a.writeBytes(ByteArray(3))
        assertFailsWith<IOException> { open().read("a") }
    }

    @Test
    fun lostKeyIsNotReplaced() {
        open().write("a", byteArrayOf(1))
        deleteKey()
        assertFailsWith<IOException> { open().read("a") }
        assertFailsWith<IOException> { open().write("b", byteArrayOf(2)) }
        assertEquals(1, folder.listFiles()!!.size)
    }
}
