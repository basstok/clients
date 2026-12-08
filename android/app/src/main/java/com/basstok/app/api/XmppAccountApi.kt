package com.basstok.app.api

import com.basstok.app.httpsAuthenticationOrigin
import com.basstok.app.model.requiredInt
import com.basstok.app.model.requiredLong
import com.basstok.app.model.strictString
import com.basstok.app.secure.OmemoPublicKey
import com.basstok.app.secure.OmemoPublicKeySize
import com.basstok.app.secure.xmppBytes
import org.json.JSONObject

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
    val boundDeviceCredentials: Boolean = false,
    val readableHistoryRecovery: Boolean = false,
    val encryptedRooms: Boolean = false,
)

// Preserve the one-time value in the caller's current presentation only.
internal class XmppAppPassword(val id: String, val password: String)

internal data class XmppInstallationIdentity(val device: UInt, val identityKey: String) {
    init {
        require(device != 0u)
        val encoded = xmppBytes(identityKey, OmemoPublicKeySize, OmemoPublicKeySize)
        OmemoPublicKey(encoded)
        require((1 until encoded.size).any { encoded[it] != 0.toByte() })
    }

    fun json() = JSONObject().put("device", device.toLong()).put("identity_key", identityKey)

    companion object {
        fun fromJson(value: JSONObject) = XmppInstallationIdentity(
            value.requiredLong("device", minimum = 1, maximum = UInt.MAX_VALUE.toLong()).toUInt(),
            value.strictString("identity_key"),
        )
    }
}

internal data class XmppInstallationProposal(
    val device: XmppInstallationIdentity,
    val previous: XmppInstallationIdentity? = null,
) {
    init {
        require(previous == null || previous == device ||
            (previous.device != device.device && previous.identityKey != device.identityKey))
    }

    fun json(): JSONObject = JSONObject().put("device", device.json()).also { value ->
        previous?.let { value.put("previous", it.json()) }
    }

    companion object {
        fun fromJson(value: JSONObject) = XmppInstallationProposal(
            XmppInstallationIdentity.fromJson(value.getJSONObject("device")),
            if (value.has("previous")) XmppInstallationIdentity.fromJson(value.getJSONObject("previous")) else null,
        )
    }
}

internal data class XmppCredentialStatus(val id: String, val activeInstallation: XmppInstallationIdentity?)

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
    require(!profile.has("bound_device_credentials") || profile.get("bound_device_credentials") is Boolean)
    require(!profile.has("readable_history_recovery") || profile.get("readable_history_recovery") is Boolean)
    require(!profile.has("encrypted_rooms") || profile.get("encrypted_rooms") is Boolean)
    val sent = profile.optBoolean("sent_archive", false)
    val inbox = profile.optBoolean("archive_inbox", false)
    val guarded = profile.optBoolean("guarded_device_enrollment", false)
    val bound = profile.optBoolean("bound_device_credentials", false)
    val recovery = profile.optBoolean("readable_history_recovery", false)
    val rooms = profile.optBoolean("encrypted_rooms", false)
    require(!(sent || inbox || guarded) || jid.substringAfter('@') == host)
    require(!bound || guarded)
    require(!recovery || bound)
    require(!rooms || sent && inbox && bound)
    return XmppAccountEndpoint(jid, host, port, sent, inbox, guarded, bound, recovery, rooms)
}

internal suspend fun BasstokApi.xmppAppPasswords(): List<String> =
    xmppCredentialStatuses().map { it.id }

internal suspend fun BasstokApi.xmppCredentialStatuses(): List<XmppCredentialStatus> {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    return decodeXmppCredentialStatuses(request(CredentialsPath, auth = true, expectedStatus = 200,
        maximumResponseBytes = XmppResponseBytes))
}

internal fun decodeXmppCredentialStatuses(value: JSONObject): List<XmppCredentialStatus> {
    val items = value.getJSONArray("items")
    require(items.length() <= MaximumXmppAppPasswords)
    return List(items.length()) { index ->
        val item = items.getJSONObject(index)
        val id = item.strictString("id")
        require(hexCredential.matches(id))
        val active = if (item.has("active_installation"))
            XmppInstallationIdentity.fromJson(item.getJSONObject("active_installation")) else null
        XmppCredentialStatus(id, active)
    }.also { statuses ->
        require(statuses.distinctBy { it.id }.size == statuses.size &&
            statuses.count { it.activeInstallation != null } <= 1)
    }
}

internal suspend fun BasstokApi.createXmppAppPassword(proposal: XmppInstallationProposal? = null): XmppAppPassword {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    val body = proposal?.let { JSONObject().put("installation", it.json()) }
    val created = request(CredentialsPath, method = "POST", body = body, auth = true,
        expectedStatus = 201, maximumResponseBytes = XmppResponseBytes)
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
