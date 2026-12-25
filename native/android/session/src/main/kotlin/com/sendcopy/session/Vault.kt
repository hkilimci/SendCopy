package com.sendcopy.session

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json

internal val StorageJson = Json { ignoreUnknownKeys = true }

/** The stable identity of this device. The relay binds the ID to the key of the seed. */
class DeviceIdentity(val id: String, val seed: ByteArray) {
    companion object {
        private const val NAME = "identity"

        @Serializable
        private class Saved(val id: String, val seed: ByteArray)

        fun loadOrCreate(secrets: SecretStore, generateSeed: () -> ByteArray): DeviceIdentity {
            secrets.read(NAME)?.let { return decode(it) }
            val created = DeviceIdentity(UUID.randomUUID().toString(), generateSeed())
            secrets.write(NAME, StorageJson.encodeToString(Saved(created.id, created.seed)).encodeToByteArray())
            return created
        }

        /** The message never contains the saved text, because that holds the seed. */
        private fun decode(content: ByteArray): DeviceIdentity {
            val saved = try { StorageJson.decodeFromString<Saved>(content.decodeToString()) } catch (_: SerializationException) { null }
            if (saved == null || saved.seed.size != 32 || !isId(saved.id)) throw IOException("The saved identity is not valid.")
            return DeviceIdentity(saved.id, saved.seed)
        }
    }
}

/** Encrypted files in one private folder. A file that was changed or renamed cannot be read. The calls block. */
class Vault private constructor(private val root: File, private val key: SecretKeySpec) {
    private val random = SecureRandom()
    private val staging = File(root, "staging")

    fun save(name: String, content: ByteArray) {
        val nonce = ByteArray(NONCE_SIZE).also(random::nextBytes)
        val encrypted = cipher(Cipher.ENCRYPT_MODE, name, nonce).doFinal(content)
        val file = fileOf(name)
        createFolder(file.parentFile)
        val temporary = File(file.path + ".tmp")
        // Replace the file in one step, so that a crash leaves the old or the new content.
        FileOutputStream(temporary).use {
            it.write(nonce)
            it.write(encrypted)
            it.fd.sync()
        }
        Files.move(temporary.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
    }

    /** Null when the file does not exist. */
    fun load(name: String): ByteArray? {
        val file = fileOf(name)
        if (!file.exists()) return null
        val content = file.readBytes()
        if (content.size < NONCE_SIZE + TAG_BITS / 8) throw IOException("$name is damaged.")
        return cipher(Cipher.DECRYPT_MODE, name, content.copyOf(NONCE_SIZE)).doFinal(content, NONCE_SIZE, content.size - NONCE_SIZE)
    }

    internal inline fun <reified T> saveJson(name: String, value: T) = save(name, StorageJson.encodeToString(value).encodeToByteArray())
    internal inline fun <reified T> loadJson(name: String): T? = load(name)?.let { StorageJson.decodeFromString<T>(it.decodeToString()) }

    fun remove(name: String) {
        Files.deleteIfExists(fileOf(name).toPath())
    }

    /** Names of the files in a folder of the vault. */
    fun list(folder: String): List<String> =
        File(root, folder).listFiles().orEmpty().filter { it.name.endsWith(EXTENSION) }.map { "$folder/${it.name.removeSuffix(EXTENSION)}" }

    /** Space for work folders. A folder that does not exist yet reports no space, so the next one above it answers. */
    fun freeSpace(): Long = generateSequence(staging) { it.parentFile }.first { it.exists() }.usableSpace

    /** Private folder for the unencrypted files of one transfer. */
    fun createWorkFolder(transferId: String): File {
        // The ID can come from another device and must not lead to another folder.
        if (!isId(transferId)) throw IOException("The transfer ID is not valid.")
        return createFolder(File(staging, transferId.lowercase()))
    }

    /** Deletes the work folder that holds [path]. */
    fun removeWorkFolder(path: String) {
        val folder = File(path).absoluteFile.parentFile ?: return
        if (folder.parentFile == staging) folder.deleteRecursively()
    }

    /** Deletes work folders that no path in [used] refers to, for example after a crash. */
    fun removeUnusedWorkFolders(used: List<String>) {
        val keep = used.map { File(it).absoluteFile.parentFile }.toSet()
        for (folder in staging.listFiles().orEmpty()) if (folder !in keep) folder.deleteRecursively()
    }

    private fun fileOf(name: String) = File(root, name + EXTENSION)

    private fun cipher(mode: Int, name: String, nonce: ByteArray) = Cipher.getInstance("AES/GCM/NoPadding").apply {
        init(mode, key, GCMParameterSpec(TAG_BITS, nonce))
        updateAAD(name.encodeToByteArray())
    }

    companion object {
        private const val KEY_NAME = "vault-key"
        private const val EXTENSION = ".enc"
        private const val NONCE_SIZE = 12
        private const val TAG_BITS = 128

        fun open(folder: File, secrets: SecretStore): Vault {
            val root = createFolder(folder.absoluteFile)
            secrets.read(KEY_NAME)?.let { return Vault(root, SecretKeySpec(it, "AES")) }
            // A new key would make the existing files unreadable for good.
            if (root.listFiles().orEmpty().any { it.name.endsWith(EXTENSION) }) throw IOException("The key of the saved data is missing. The data was not changed.")
            val key = ByteArray(32).also(SecureRandom()::nextBytes)
            secrets.write(KEY_NAME, key)
            return Vault(root, SecretKeySpec(key, "AES"))
        }

        private fun createFolder(folder: File): File {
            Files.createDirectories(folder.toPath())
            return folder
        }
    }
}

private val idPattern = Regex("[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
private fun isId(text: String) = idPattern.matches(text)
