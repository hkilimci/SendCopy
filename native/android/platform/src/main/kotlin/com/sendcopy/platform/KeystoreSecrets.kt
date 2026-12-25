package com.sendcopy.platform

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.sendcopy.session.SecretStore
import java.io.File
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.MessageDigest
import java.security.ProviderException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Small encrypted files. Their key never leaves the Android Keystore, so a copy of the files is
 * useless on another device. No message contains a secret or its name.
 */
class KeystoreSecrets(private val folder: File, private val alias: String = "sendcopy.secrets") : SecretStore {
    override fun read(name: String): ByteArray? = guard {
        val file = fileOf(name)
        if (!file.exists()) return null
        val content = file.readBytes()
        if (content.size <= NONCE_SIZE) throw IOException(DAMAGED)
        val key = key() ?: throw IOException(MISSING)
        cipher(Cipher.DECRYPT_MODE, key, name, GCMParameterSpec(TAG_BITS, content, 0, NONCE_SIZE))
            .doFinal(content, NONCE_SIZE, content.size - NONCE_SIZE)
    }

    override fun write(name: String, value: ByteArray) = guard {
        // The Keystore chooses the nonce.
        val cipher = cipher(Cipher.ENCRYPT_MODE, key() ?: createKey(), name, null)
        val encrypted = cipher.doFinal(value)
        folder.mkdirs()
        val file = fileOf(name)
        val temporary = File(file.path + ".tmp")
        temporary.outputStream().use {
            it.write(cipher.iv)
            it.write(encrypted)
            it.fd.sync()
        }
        if (!temporary.renameTo(file)) throw IOException("A secret could not be saved.")
    }

    override fun remove(name: String) {
        val file = fileOf(name)
        if (!file.delete() && file.exists()) throw IOException("A secret could not be deleted.")
    }

    private fun key() = KeyStore.getInstance(PROVIDER).apply { load(null) }.getKey(alias, null) as SecretKey?

    private fun createKey(): SecretKey {
        // A new key would make the existing secrets unreadable for good.
        if (folder.listFiles().orEmpty().any { !it.name.endsWith(".tmp") }) throw IOException(MISSING)
        val purposes = KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        // The key also works while the phone is locked, because transfers continue then.
        val specification = KeyGenParameterSpec.Builder(alias, purposes)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER).apply { init(specification) }.generateKey()
    }

    /** The name is part of the protected content, so one secret cannot take the place of another. */
    private fun cipher(mode: Int, key: SecretKey, name: String, nonce: GCMParameterSpec?) = Cipher.getInstance("AES/GCM/NoPadding").apply {
        init(mode, key, nonce)
        updateAAD(name.encodeToByteArray())
    }

    /** A name can be an address, which is no file name. */
    private fun fileOf(name: String) =
        File(folder, MessageDigest.getInstance("SHA-256").digest(name.encodeToByteArray()).joinToString("") { "%02x".format(it) })

    private inline fun <T> guard(action: () -> T): T = try {
        action()
    } catch (error: GeneralSecurityException) {
        throw IOException(DAMAGED, error)
    } catch (error: ProviderException) {
        throw IOException("The Android Keystore does not answer.", error)
    }

    private companion object {
        const val PROVIDER = "AndroidKeyStore"
        const val NONCE_SIZE = 12
        const val TAG_BITS = 128
        const val DAMAGED = "A saved secret cannot be read."
        const val MISSING = "The key of the saved data is missing."
    }
}
