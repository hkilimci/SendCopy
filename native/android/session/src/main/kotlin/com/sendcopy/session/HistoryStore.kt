package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.ClipFormat
import com.sendcopy.domain.ClipHistory
import com.sendcopy.domain.ClipPart
import com.sendcopy.domain.StoredFile
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.time.Instant
import java.util.UUID
import kotlinx.serialization.Serializable

/**
 * Stores each entry in its own encrypted file, so a new item writes one entry and a small index
 * instead of the whole history. Not thread safe.
 */
class HistoryStore(private val vault: Vault) {
    @Serializable
    private class Index(
        val ids: List<String>,
        val pins: List<String>,
        /** Here and not in the entries, so that reading a picture does not write it again. Older versions saved none. */
        val pictureTexts: Map<String, String> = emptyMap(),
    )

    private val stored = mutableSetOf<UUID>()
    private var unreadable = emptyList<UUID>()

    /** Entries that exist but cannot be read. They stay on disk until the user clears the history. */
    val unreadableCount get() = unreadable.size

    fun load(): ClipHistory {
        val index = vault.loadJson<Index>(INDEX) ?: return ClipHistory.Empty
        val ids = index.ids.map(UUID::fromString)
        val entries = ids.mapNotNull { id ->
            stored += id
            try {
                vault.load(nameOf(id))?.let(::decode)?.let { entry -> index.pictureTexts["$id"]?.let(entry::withPictureText) ?: entry }
            } catch (_: Exception) {
                unreadable += id
                null
            }
        }
        // Left over from a crash between an entry and the index.
        val known = ids.map(::nameOf).toSet()
        for (name in vault.list(FOLDER)) if (name !in known) vault.remove(name)
        return ClipHistory.restore(entries, index.pins.map(UUID::fromString))
    }

    fun save(history: ClipHistory) {
        for (entry in history.entries) {
            if (entry.id in stored) continue
            vault.save(nameOf(entry.id), encode(entry))
            stored += entry.id
        }
        val ids = history.entries.map { it.id } + unreadable
        val texts = history.entries.mapNotNull { entry -> entry.pictureText?.let { "${entry.id}" to it } }.toMap()
        vault.saveJson(INDEX, Index(ids.map(UUID::toString), history.pins.map(UUID::toString), texts))
        for (id in stored - ids.toSet()) {
            vault.remove(nameOf(id))
            stored -= id
        }
    }

    /** The next save deletes the unreadable entries. */
    fun forgetUnreadable() {
        unreadable = emptyList()
    }

    private companion object {
        const val FOLDER = "entries"
        const val INDEX = "index"

        fun nameOf(id: UUID) = "$FOLDER/$id"

        /** Binary, because base64 in JSON makes images a third larger. */
        fun encode(entry: ClipEntry): ByteArray {
            val bytes = ByteArrayOutputStream()
            DataOutputStream(bytes).run {
                writeText(entry.id.toString())
                writeLong(entry.created.epochSecond)
                writeInt(entry.created.nano)
                writeText(entry.origin)
                writeInt(entry.parts.size)
                for (part in entry.parts) {
                    writeText(part.format.wireName)
                    writeBlock(part.data)
                }
                writeInt(entry.files.size)
                for (file in entry.files) {
                    writeText(file.uri)
                    writeText(file.name)
                }
                writeBoolean(entry.isSensitive)
            }
            return bytes.toByteArray()
        }

        fun decode(content: ByteArray) = DataInputStream(content.inputStream()).run {
            ClipEntry(
                id = UUID.fromString(readText()),
                created = Instant.ofEpochSecond(readLong(), readInt().toLong()),
                origin = readText(),
                parts = List(readInt()) { ClipPart(formatOf(readText()), readBlock()) },
                files = List(readInt()) { StoredFile(readText(), readText()) },
                // Entries of older versions end here.
                isSensitive = available() > 0 && readBoolean(),
            )
        }

        // `writeUTF` cannot hold more than 64 KB.
        fun DataOutputStream.writeBlock(data: ByteArray) {
            writeInt(data.size)
            write(data)
        }
        fun DataOutputStream.writeText(text: String) = writeBlock(text.encodeToByteArray())
        fun DataInputStream.readBlock() = ByteArray(readInt()).also(::readFully)
        fun DataInputStream.readText() = readBlock().decodeToString()
    }
}

/** Name of the format in the shared clipboard bundle. */
internal val ClipFormat.wireName get() = name.lowercase()
internal fun formatOf(name: String) = ClipFormat.entries.find { it.wireName == name } ?: throw IOException("Unknown clipboard format.")
