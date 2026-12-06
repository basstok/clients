package com.basstok.app.api

import com.basstok.app.localized

import java.net.URI

object BasstokEndpoint {
    fun normalizeBaseUrl(input: String, allowLocalHttp: Boolean): String {
        var trimmed = input.trim().trimEnd('/')
        if (Regex("[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?").matches(trimmed) &&
            !(allowLocalHttp && isLocalHost(trimmed))) trimmed += ".basstok.com"
        val candidate = if (SCHEME_PREFIX.containsMatchIn(trimmed)) {
            trimmed
        } else {
            val local = runCatching { URI("basstok://$trimmed").host }
                .getOrNull()
                ?.let(::isLocalHost) == true
            "${if (allowLocalHttp && local) "http" else "https"}://$trimmed"
        }
        val uri = try {
            URI(candidate)
        } catch (_: Exception) {
            throw IllegalArgumentException(localized("Enter a valid Basstok address."))
        }
        require(uri.host != null && uri.rawUserInfo == null && uri.rawQuery == null && uri.rawFragment == null) {
            localized("Enter the Basstok address without a path, query, or sign-in details.")
        }
        require(uri.rawPath.isNullOrEmpty()) {
            localized("Enter the Basstok address without a path.")
        }
        require(uri.port == -1 || uri.port in 1..65_535) {
            localized("Enter a valid Basstok address.")
        }
        val local = isLocalHost(uri.host)
        require(uri.scheme.equals("https", true) || (allowLocalHttp && local && uri.scheme.equals("http", true))) {
            localized("Basstok requires an HTTPS address (local debug sites may use HTTP).")
        }
        val scheme = uri.scheme.lowercase()
        val port = when {
            scheme == "https" && uri.port == 443 -> -1
            scheme == "http" && uri.port == 80 -> -1
            else -> uri.port
        }
        return URI(
            scheme,
            null,
            uri.host.lowercase(),
            port,
            null,
            null,
            null,
        ).toASCIIString()
    }

    fun url(baseUrl: String, path: String, parameters: Map<String, Any?> = emptyMap()): String {
        require(path.startsWith("/"))
        val query = parameters.entries
            .filter { it.value != null }
            .joinToString("&") { (key, value) ->
                "${pathSegment(key)}=${pathSegment(value.toString())}"
            }
        return baseUrl + path + if (query.isEmpty()) "" else "?$query"
    }

    fun pathSegment(value: String): String = buildString(value.length) {
        for (byte in value.toByteArray(Charsets.UTF_8)) {
            val unsigned = byte.toInt() and 0xff
            if (unsigned in 'a'.code..'z'.code || unsigned in 'A'.code..'Z'.code ||
                unsigned in '0'.code..'9'.code || unsigned == '-'.code ||
                unsigned == '.'.code || unsigned == '_'.code || unsigned == '~'.code
            ) {
                append(unsigned.toChar())
            } else {
                append('%')
                append(HEX[unsigned ushr 4])
                append(HEX[unsigned and 0x0f])
            }
        }
    }

    private fun isLocalHost(host: String): Boolean =
        host.equals("localhost", true) || host == "127.0.0.1" || host == "10.0.2.2"

    private val SCHEME_PREFIX = Regex("^[A-Za-z][A-Za-z0-9+.-]*://")
    private const val HEX = "0123456789ABCDEF"
}
