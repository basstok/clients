package com.basstok.app.model

import org.json.JSONObject


internal fun newMessagePhoneNumber(input: String): String? {
    if (input.toByteArray().size > 64) return null
    return input.filter { it !in " ()-." }.takeIf(::validPhoneNumber)
}

internal fun newMessageEmailAddress(input: String): String? {
    val value = input.trim()
    val parts = value.split('@')
    if (value.toByteArray().size > 254 || parts.size != 2) return null
    val local = parts[0]
    val domain = parts[1]
    val alphanumeric = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    val localCharacters = alphanumeric + "!#\$%&'*+-/=?^_`{|}~."
    if (local.isEmpty() || local.toByteArray().size > 64 || local.startsWith('.') || local.endsWith('.') ||
        local.contains("..") || local.any { it !in localCharacters } || '.' !in domain) return null
    if (domain.split('.').any { label -> label.isEmpty() || label.length > 63 ||
        label.first() !in alphanumeric || label.last() !in alphanumeric || label.any { it !in alphanumeric && it != '-' } }) return null
    return value
}

enum class EmailSendStatus { unconfirmed, accepted, failed }
data class MessageOutgoingEmail(val connectionId: String, val from: String, val to: String,
    val subject: String, val messageId: String, val replyToMessageId: String?, val status: EmailSendStatus, val text: String) {
    init {
        require(connectionId.isNotEmpty() && messageId.isNotEmpty() && from.isNotEmpty() && to.isNotEmpty())
        require(from.toByteArray().size <= 254 && to.toByteArray().size <= 254 && subject.toByteArray().size <= 512)
    }
}
internal fun messageOutgoingEmail(value: JSONObject) = MessageOutgoingEmail(
    value.strictString("connection_id"), value.strictString("from"), value.strictString("to"),
    value.strictString("subject"), value.strictString("message_id"), value.optionalStrictString("reply_to_message_id"),
    EmailSendStatus.valueOf(value.strictString("status")), value.strictString("text"))
