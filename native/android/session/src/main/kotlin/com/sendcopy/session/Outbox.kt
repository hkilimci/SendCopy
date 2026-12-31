package com.sendcopy.session

import com.sendcopy.domain.ClipEntry
import com.sendcopy.domain.Outgoing
import com.sendcopy.domain.ReceivedFile
import com.sendcopy.domain.SharedFile
import com.sendcopy.domain.TransferJob
import java.io.File
import java.io.IOException
import java.io.InputStream
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray

/** A private copy that is ready to be sent, alone in its work folder. */
internal class Prepared(val path: String, val name: String, val title: String, val isClipboard: Boolean)

/** Copies content into private work folders, because the permission to read a shared file ends soon. */
internal class Outbox(private val core: Core, private val vault: Vault, private val files: PhoneFiles, private val io: CoroutineDispatcher) {
    /** True while files are copied. A large file takes some time. */
    val isPreparing = MutableStateFlow(false)
    private var running = 0

    /** Prepares all items or none of them. */
    suspend fun prepare(items: List<Outgoing>): List<Prepared> {
        val free = withContext(io) { vault.freeSpace() }
        for (item in items) if (item is Outgoing.File) item.file.size?.let { check(item.file, it, free) }
        val done = mutableListOf<Prepared>()
        isPreparing.value = ++running > 0
        try {
            for (item in items) done += when (item) {
                is Outgoing.File -> copy(item.file)
                is Outgoing.Clip -> pack(item.entry)
            }
            return done
        } catch (error: Throwable) {
            for (item in done) vault.removeWorkFolder(item.path)
            throw error
        } finally {
            isPreparing.value = --running > 0
        }
    }

    private suspend fun copy(file: SharedFile) = inWorkFolder { folder ->
        val target = File(folder, "content")
        val size = withContext(io) {
            try {
                files.open(file.uri).use { it.copyTo(target) }
            } catch (error: IOException) {
                throw SessionException("${file.name} could not be copied: ${error.text}")
            } catch (_: SecurityException) {
                throw SessionException("${file.name} can no longer be read. Share it again.")
            }
        }
        // The other app may not know the size, or tell a wrong one.
        check(file, size, Long.MAX_VALUE)
        val name = ReceivedFile.safeName(file.name)
        Prepared(target.path, name, name, isClipboard = false)
    }

    /** Packs clipboard formats into one file. */
    private suspend fun pack(entry: ClipEntry) = inWorkFolder { folder ->
        val bundle = File(folder, TransferJob.BUNDLE_NAME)
        val parts = entry.parts.map { it to File(folder, it.format.wireName) }
        withContext(io) { for ((part, file) in parts) file.writeBytes(part.data) }
        core.call(request("pack_clipboard_bundle") {
            putJsonArray("parts") {
                for ((part, file) in parts) addJsonObject {
                    put("format", part.format.wireName)
                    put("path", file.path)
                }
            }
            put("destination", bundle.path)
        }, CoreLane.Own)
        withContext(io) {
            for ((_, file) in parts) file.delete()
            Prepared(bundle.path, bundle.name, entry.title, isClipboard = true)
        }
    }

    private suspend fun inWorkFolder(work: suspend (File) -> Prepared): Prepared {
        val folder = withContext(io) { vault.createWorkFolder(TransferJob.newId()) }
        try {
            return work(folder)
        } catch (error: Throwable) {
            folder.deleteRecursively()
            throw error
        }
    }

    private fun check(file: SharedFile, size: Long, free: Long) {
        SharedFile.problem(size, free)?.let { throw SessionException("${file.name} cannot be sent. $it") }
    }

    /** Stops before the phone is full, because a stream can be endless. */
    private fun InputStream.copyTo(target: File): Long = target.outputStream().use { output ->
        val buffer = ByteArray(256 * 1024)
        var size = 0L
        var checked = 0L
        while (true) {
            val count = read(buffer)
            if (count < 0) break
            output.write(buffer, 0, count)
            size += count
            if (size - checked < SharedFile.RESERVE / 4) continue
            checked = size
            if (target.usableSpace < SharedFile.reserve(size)) throw IOException("This phone does not have enough free space.")
        }
        size
    }
}
