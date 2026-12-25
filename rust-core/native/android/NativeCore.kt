package com.sendcopy.core

/**
 * JNI bridge to the same Rust C ABI. The embedding app loads libsendcopy_core
 * and libsendcopy_jni for its ABI, persists a stable identity seed with its
 * secure-storage adapter, and calls connect/call from Dispatchers.IO.
 */
class NativeCore : AutoCloseable {
    companion object {
        init {
            System.loadLibrary("sendcopy_core")
            System.loadLibrary("sendcopy_jni")
        }

        @JvmStatic private external fun nativeVersion(): Int
        @JvmStatic private external fun nativeCreate(): Long
        @JvmStatic private external fun nativeGenerateSeed(): ByteArray?
        @JvmStatic private external fun nativeConnect(handle: Long, config: ByteArray, seed: ByteArray): ByteArray?
        @JvmStatic private external fun nativeCall(handle: Long, request: ByteArray): ByteArray?
        @JvmStatic private external fun nativeProgress(handle: Long): ByteArray?
        @JvmStatic private external fun nativeCancel(handle: Long, transferId: ByteArray): Int
        @JvmStatic private external fun nativeClose(handle: Long): Int

        fun generateSeed(): ByteArray = nativeGenerateSeed()
            ?: error("Cannot generate SendCopy identity seed")
    }

    private val handle = java.util.concurrent.atomic.AtomicLong(
        if (nativeVersion() == 3) nativeCreate() else 0L
    )
    init { check(handle.get() != 0L) { "Cannot create SendCopy engine" } }
    private fun currentHandle(): Long = handle.get().also { check(it != 0L) { "Engine closed" } }
    private fun response(bytes: ByteArray?): String = bytes?.toString(Charsets.UTF_8) ?: error("Empty native result")

    fun connect(configurationJson: String, seed: ByteArray): String {
        require(seed.size == 32)
        val copy = seed.copyOf()
        try {
            return response(nativeConnect(currentHandle(), configurationJson.toByteArray(Charsets.UTF_8), copy))
        } finally {
            copy.fill(0)
        }
    }

    fun call(requestJson: String): String =
        response(nativeCall(currentHandle(), requestJson.toByteArray(Charsets.UTF_8)))

    /** Requests cancellation of one running transfer from any thread. */
    fun cancel(transferId: String): Boolean =
        nativeCancel(currentHandle(), transferId.toByteArray(Charsets.UTF_8)) == 1

    fun progress(): String = response(nativeProgress(currentHandle()))

    override fun close() {
        val id = handle.getAndSet(0L)
        if (id != 0L) nativeClose(id)
    }
}
