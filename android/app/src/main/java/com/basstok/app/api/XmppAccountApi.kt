package com.basstok.app.api

import com.basstok.app.httpsAuthenticationOrigin
import com.basstok.app.model.requiredInt
import com.basstok.app.model.strictString

internal const val XmppAccountPath = "/api/v1/xmpp"
private const val CredentialsPath = "$XmppAccountPath/credentials"
internal const val MaximumXmppAppPasswords = 8
private const val XmppResponseBytes = 4096
private val hexCredential = Regex("[0-9a-f]{64}")
private val dnsLabel = Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")

internal data class XmppAccountEndpoint(
    val jid: String,
    val host: String,
    val port: Int,
    val sentArchive: Boolean = false,
    val archiveInbox: Boolean = false,
    val guardedDeviceEnrollment: Boolean = false,
)

// Preserve the one-time value in the caller's current presentation only.
internal class XmppAppPassword(val id: String, val password: String)

internal fun xmppDnsName(value: String): Boolean =
    value.length in 1..253 && value.split('.').all(dnsLabel::matches)

internal fun validHostedXmppJid(jid: String): Boolean =
    hexCredential.matches(jid.substringBefore('@')) && xmppDnsName(jid.substringAfter('@', ""))

internal suspend fun BasstokApi.xmppAccountEndpoint(): XmppAccountEndpoint? {
    if (httpsAuthenticationOrigin(baseUrl) == null) return null
    val profile = try {
        request(XmppAccountPath, auth = true, expectedStatus = 200, maximumResponseBytes = XmppResponseBytes)
    } catch (failure: ApiFailure) {
        if (failure.status == 404 || failure.status == 403) return null
        throw failure
    }
    require(profile.strictString("tls") == "direct" &&
        profile.strictString("omemo") == "eu.siacs.conversations.axolotl")
    val jid = profile.strictString("jid")
    val host = profile.strictString("host")
    val port = profile.requiredInt("port", minimum = 1, maximum = 65535)
    require(validHostedXmppJid(jid) && xmppDnsName(host))
    require(!profile.has("sent_archive") || profile.get("sent_archive") is Boolean)
    require(!profile.has("archive_inbox") || profile.get("archive_inbox") is Boolean)
    require(!profile.has("guarded_device_enrollment") || profile.get("guarded_device_enrollment") is Boolean)
    val sent = profile.optBoolean("sent_archive", false)
    val inbox = profile.optBoolean("archive_inbox", false)
    val guarded = profile.optBoolean("guarded_device_enrollment", false)
    require(!(sent || inbox || guarded) || jid.substringAfter('@') == host)
    return XmppAccountEndpoint(jid, host, port, sent, inbox, guarded)
}

internal suspend fun BasstokApi.xmppAppPasswords(): List<String> {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    val items = request(CredentialsPath, auth = true, expectedStatus = 200,
        maximumResponseBytes = XmppResponseBytes).getJSONArray("items")
    require(items.length() <= MaximumXmppAppPasswords)
    return List(items.length()) { index ->
        items.getJSONObject(index).strictString("id").also { require(hexCredential.matches(it)) }
    }.also { ids -> require(ids.distinct().size == ids.size) }
}

internal suspend fun BasstokApi.createXmppAppPassword(): XmppAppPassword {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    val created = request(CredentialsPath, method = "POST", auth = true, expectedStatus = 201,
        maximumResponseBytes = XmppResponseBytes)
    val id = created.strictString("id")
    val password = created.strictString("password")
    require(hexCredential.matches(id) && hexCredential.matches(password))
    return XmppAppPassword(id, password)
}

internal suspend fun BasstokApi.revokeXmppAppPassword(id: String) {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    require(hexCredential.matches(id))
    request("$CredentialsPath/$id", method = "DELETE", auth = true, expectedStatus = 204, expectBody = false)
}
