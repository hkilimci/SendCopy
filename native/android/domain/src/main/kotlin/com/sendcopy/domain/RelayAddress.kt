package com.sendcopy.domain

import java.net.URI
import java.net.URISyntaxException

object RelayAddress {
    /**
     * The relay of SendCopy. The user can also choose an own one. This is its first address. It stays the name of the relay in
     * the saved groups, transfers and settings, so it never changes.
     */
    const val SENDCOPY = "https://sendcopy-production.up.railway.app"

    /** Where the relay of SendCopy is now. */
    const val SENDCOPY_NOW = "https://relay.sendcopy.cc"

    /** The address to connect to, for a relay from [normalize]. */
    fun toConnect(relay: String): String = if (relay == SENDCOPY) SENDCOPY_NOW else relay

    private val defaultPorts = mapOf("https" to 443, "wss" to 443, "http" to 80, "ws" to 80)
    private val loopback = Regex("""localhost|127(\.\d{1,3}){3}|\[::1]""")

    /**
     * Returns one spelling for each relay, because saved groups and transfers refer to it.
     * Null when the address is not usable. Only this phone may be reached without TLS.
     */
    fun normalize(input: String): String? {
        val uri = try { URI(input.trim()) } catch (_: URISyntaxException) { return null }
        val scheme = uri.scheme?.lowercase()
        val host = uri.host?.lowercase() ?: return null
        val isEncrypted = scheme == "https" || scheme == "wss"
        val isLocal = (scheme == "http" || scheme == "ws") && loopback.matches(host)
        if (uri.rawUserInfo != null || uri.port > 65535 || !(isEncrypted || isLocal)) return null
        val port = if (uri.port == -1 || uri.port == defaultPorts[scheme]) "" else ":${uri.port}"
        return "$scheme://$host$port${uri.rawPath.orEmpty()}".trimEnd('/').let { if (it == SENDCOPY_NOW) SENDCOPY else it }
    }
}
