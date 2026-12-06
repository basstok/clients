package com.basstok.app.model

import org.json.JSONObject


data class MessageSip(val from: String, val to: String, val direction: String, val status: String, val text: String) {
    init {
        require(from.isNotBlank() && to.isNotBlank())
        require(direction in setOf("incoming", "outgoing"))
        require(status in setOf("received", "unconfirmed", "accepted", "failed"))
        require(text.toByteArray(Charsets.UTF_8).size <= 8192 && safeSipText(text))
        require((direction == "incoming") == (status == "received"))
    }
    fun json() = JSONObject().put("from", from).put("to", to).put("direction", direction).put("status", status).put("text", text)
}

internal fun messageSip(value: JSONObject) = MessageSip(value.strictString("from"), value.strictString("to"),
    value.strictString("direction"), value.strictString("status"), value.strictString("text"))

internal fun validSipText(text: String): Boolean = text.isNotEmpty() && text.toByteArray(Charsets.UTF_8).size <= 1024 &&
    safeSipText(text)

private fun safeSipText(text: String): Boolean =
    text.all { it.code >= 32 && it.code != 127 || it in "\r\n\t" } && Charsets.UTF_8.newEncoder().canEncode(text)

internal fun validSipRecipient(value: String): Boolean {
    if (validCallingNumber(value)) return true
    if (!value.startsWith("sip:") || value.length > 386) return false
    val parts = value.removePrefix("sip:").split('@')
    if (parts.size != 2 || !Regex("[A-Za-z0-9+_.-]{1,128}").matches(parts[0])) return false
    val domain = parts[1]
    return domain.length in 1..253 && '.' in domain && domain.any { it in 'a'..'z' } && domain.split('.').all {
        it.length in 1..63 && Regex("[a-z0-9](?:[a-z0-9-]*[a-z0-9])?").matches(it)
    }
}
