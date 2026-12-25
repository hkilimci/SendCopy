package com.sendcopy.core

fun main() {
    val seed = NativeCore.generateSeed()
    check(seed.size == 32)
    seed.fill(0)
    NativeCore().use { core ->
        check(!core.cancel("none"))
        check(core.progress().contains("\"ok\":true"))
        check(core.call("{\"op\":\"lan_addresses\"}").contains("\"ok\":true"))
    }
}
