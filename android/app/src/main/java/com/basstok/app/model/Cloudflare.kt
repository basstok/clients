package com.basstok.app.model

import com.basstok.app.managedAuthenticationOrigin
import java.net.URI
import org.json.JSONObject

internal enum class CloudflareAuthorizationState { AwaitingProvider, Ready, Exchanging }
internal data class CloudflareAuthorization(val id: String, val state: CloudflareAuthorizationState, val expiresAt: ULong) {
    init { require(expiresAt > 0uL) }
}
internal enum class NativeDnsHandoff { NotActive, CleanupRequired, Complete }
internal data class CloudflareStatus(val available: Boolean, val connected: Boolean, val revocationPending: Boolean,
    val authorization: CloudflareAuthorization? = null, val certificateValidationPending: Boolean = false,
    val nativeDns: NativeDnsHandoff = NativeDnsHandoff.NotActive) {
    val nativeDnsActive get() = nativeDns != NativeDnsHandoff.NotActive
    init {
        require(!revocationPending || (!connected && authorization == null))
        require(!nativeDnsActive || !certificateValidationPending)
        require(nativeDns != NativeDnsHandoff.Complete || (!connected && !revocationPending && authorization == null))
    }
}
internal class CloudflareStart(val id: String, val authorizationUrl: String, val returnUrl: String, val expiresAt: ULong) {
    init { require(expiresAt > 0uL) }
}

internal fun cloudflareAttemptId(value: String): String = value.also { require(it.matches(Regex("[A-Za-z0-9_-]{43}"))) }
internal fun cloudflareClaimId(value: String): String = value.also { require(it.matches(Regex("[0-9a-f]{64}"))) }

internal data class CloudflareCaaData(val flags: Int, val tag: String, val value: String) {
    fun json(): JSONObject = JSONObject().put("flags", flags).put("tag", tag).put("value", value)
}
internal data class CloudflareDnsRecord(val id: String, val name: String, val type: String, val content: String,
    val ttl: Int, val proxied: Boolean?, val priority: Int?, val data: CloudflareCaaData? = null) {
    fun input() = CloudflareDnsRecordInput(name, type, content, ttl, proxied, priority, data)
    fun json(): JSONObject = input().json().put("id", id)
}
internal data class CloudflareDnsRecordInput(val name: String, val type: String, val content: String,
    val ttl: Int, val proxied: Boolean?, val priority: Int?, val data: CloudflareCaaData? = null) {
    fun json(): JSONObject = JSONObject().put("name", name).put("type", type).put("content", content)
        .put("ttl", ttl).put("proxied", proxied).put("priority", priority).put("data", data?.json())
    fun record(id: String) = CloudflareDnsRecord(id, name, type, content, ttl, proxied, priority, data)
    fun validated(apex: String) = cloudflareRecordInput(json(), apex)
}

internal data class CloudflareDnsCreation(val id: String, val record: CloudflareDnsRecordInput)

internal enum class CloudflareDnsUpdateOperation { Update, Delete }
internal data class CloudflareDnsUpdate(val id: String, val record: CloudflareDnsRecord,
    val operation: CloudflareDnsUpdateOperation = CloudflareDnsUpdateOperation.Update)
internal data class CloudflareDnsAssignment(val id: String, val record: CloudflareDnsRecord, val matches: Boolean,
    val revision: ULong = 1uL, val pendingUpdate: CloudflareDnsUpdate? = null)
internal data class CloudflareDnsInspection(val records: List<CloudflareDnsRecord>, val assignments: List<CloudflareDnsAssignment> = emptyList(),
    val pendingCreation: CloudflareDnsCreation? = null, val certificateValidationPending: Boolean = false)

private fun cloudflareRecordInput(record: JSONObject, apex: String): CloudflareDnsRecordInput {
        fun text(key: String) = record.get(key) as? String ?: error("Invalid DNS record text")
        fun integer(key: String): Int {
            val number = record.get(key)
            require(number is Number && number.toString().matches(Regex("[0-9]{1,5}")))
            return number.toString().toInt()
        }
        val name = text("name").also { require(it.length <= 253 && dnsName(it) && (it == apex || it.endsWith(".$apex"))) }
        val type = text("type").also { require(it in listOf("A", "AAAA", "CNAME", "MX", "TXT", "CAA", "NS")) }
        val content = text("content").also { require(it.length in 1..4096 && it.all { character -> character.code in 32..126 }) }
        val ttl = integer("ttl").also { require(it == 1 || it in 30..86400) }
        val proxied = if (record.has("proxied")) record.get("proxied") as? Boolean ?: error("Invalid proxy state") else null
        val priority = if (record.has("priority")) integer("priority").also { require(it in 0..65535) } else null
        require((type == "MX") == (priority != null))
        require(if (type in listOf("A", "AAAA", "CNAME")) proxied != null else proxied != true)
        val data = if (record.has("data")) record.getJSONObject("data").let { caa ->
            val flags = caa.get("flags").also { require(it is Number && it.toString().matches(Regex("[0-9]{1,3}"))) }
                .toString().toInt().also { require(it in 0..255) }
            val tag = (caa.get("tag") as? String ?: error("Invalid CAA tag"))
                .also { require(it.matches(Regex("[A-Za-z0-9]{1,255}"))) }
            val value = (caa.get("value") as? String ?: error("Invalid CAA value"))
                .also { require(it.length <= 4096 && it.all { character -> character.code in 32..126 }) }
            CloudflareCaaData(flags, tag, value)
        } else null
        require((type == "CAA") == (data != null))
        return CloudflareDnsRecordInput(name, type, content, ttl, proxied, priority, data)
}

internal fun cloudflareDnsInspection(value: JSONObject, claim: DnsClaim): CloudflareDnsInspection {
    val generation = value.get("generation")
    require(generation is Number || (generation is String && generation.length >= 19))
    require(value.get("claim_id") == claim.id && generation.toString() == claim.generation.toString() && claim.generation > 0uL)
    val records = value.getJSONArray("records")
    require(records.length() <= 100)
    fun decode(record: JSONObject): CloudflareDnsRecord {
        val id = (record.get("id") as? String ?: error("Invalid record identity")).also { require(it.matches(Regex("[0-9a-f]{32}"))) }
        return cloudflareRecordInput(record, claim.apex).record(id)
    }
    val decoded = List(records.length()) { decode(records.getJSONObject(it)) }
    require(decoded.map { it.id }.distinct().size == decoded.size)
    val assigned = value.getJSONArray("assignments")
    require(assigned.length() <= 100)
    val assignments = List(assigned.length()) { index ->
        val entry = assigned.getJSONObject(index)
        val id = cloudflareClaimId(entry.get("id") as? String ?: error("Invalid assignment identity"))
        val record = decode(entry.getJSONObject("record"))
        val matches = entry.get("matches") as? Boolean ?: error("Invalid assignment state")
        require(!matches || record in decoded)
        val revision = cloudflareUnsigned(entry, "revision")
        val pending = if (entry.has("pending_update")) entry.getJSONObject("pending_update").let { update ->
            val updateId = cloudflareClaimId(update.get("id") as? String ?: error("Invalid update identity"))
            val desired = decode(update.getJSONObject("record"))
            val operation = when (update.getString("operation")) {
                "update" -> CloudflareDnsUpdateOperation.Update
                "delete" -> CloudflareDnsUpdateOperation.Delete
                else -> error("Invalid DNS update operation")
            }
            require(updateId != id && desired.id == record.id &&
                desired.name == record.name && desired.type == record.type)
            require(if (operation == CloudflareDnsUpdateOperation.Delete)
                desired == record && !(record.type == "NS" && record.name == claim.apex)
                else revision < ULong.MAX_VALUE && desired != record)
            CloudflareDnsUpdate(updateId, desired, operation)
        } else null
        CloudflareDnsAssignment(id, record, matches, revision, pending)
    }
    require(assignments.map { it.id }.distinct().size == assignments.size)
    require(assignments.map { it.record.id }.distinct().size == assignments.size)
    val creation = if (value.has("pending_creation")) value.getJSONObject("pending_creation").let { pending ->
        val id = cloudflareClaimId(pending.get("id") as? String ?: error("Invalid creation identity"))
        val record = cloudflareRecordInput(pending.getJSONObject("record"), claim.apex)
        require(assignments.size < 100 && assignments.none { it.id == id } && !(record.type == "NS" && record.name == claim.apex))
        CloudflareDnsCreation(id, record)
    } else null
    require(assignments.count { it.pendingUpdate != null } + (if (creation == null) 0 else 1) <= 1)
    require(assignments.none { assigned -> assignments.any { it.id == assigned.pendingUpdate?.id } })
    val certificatePending = value.get("certificate_validation_pending") as? Boolean ?: error("Invalid certificate validation status")
    require(!certificatePending || (creation == null && assignments.none { it.pendingUpdate != null }))
    return CloudflareDnsInspection(decoded, assignments, creation, certificatePending)
}

private fun cloudflareUnsigned(value: JSONObject, key: String): ULong {
    val encoded = value.get(key)
    require(encoded is Number || (encoded is String && encoded.length >= 19))
    val decimal = encoded.toString()
    require(decimal.matches(Regex("[1-9][0-9]{0,19}")))
    return decimal.toULong()
}

internal fun cloudflareStatus(value: JSONObject): CloudflareStatus {
    fun boolean(key: String) = (value.get(key) as? Boolean) ?: error("Invalid Cloudflare status")
    val authorization = if (value.has("authorization")) value.getJSONObject("authorization").let {
        CloudflareAuthorization(cloudflareAttemptId(it.getString("id")), when (it.getString("state")) {
            "awaiting_provider" -> CloudflareAuthorizationState.AwaitingProvider
            "ready" -> CloudflareAuthorizationState.Ready
            "exchanging" -> CloudflareAuthorizationState.Exchanging
            else -> error("Invalid Cloudflare authorization")
        }, cloudflareUnsigned(it, "expires_at"))
    } else null
    return CloudflareStatus(boolean("available"), boolean("connected"), boolean("revocation_pending"), authorization,
        boolean("certificate_validation_pending"), when (value.getString("native_dns")) {
            "not_active" -> NativeDnsHandoff.NotActive
            "cleanup_required" -> NativeDnsHandoff.CleanupRequired
            "complete" -> NativeDnsHandoff.Complete
            else -> error("Invalid native DNS handoff")
        })
}

internal fun cloudflareReturnUrl(value: String): Boolean = runCatching {
    require(value.length <= 2048)
    val uri = URI(value)
    uri.rawPath == "/oauth/cloudflare/return" && uri.rawQuery == null && uri.rawFragment == null &&
        managedAuthenticationOrigin("${uri.scheme}://${uri.rawAuthority}") != null
}.getOrDefault(false)

internal fun cloudflareStart(value: JSONObject): CloudflareStart {
    val authorization = value.getString("authorization_url")
    require(authorization.length <= 8192)
    val uri = URI(authorization)
    require(uri.scheme == "https" && uri.host == "dash.cloudflare.com" && uri.rawUserInfo == null &&
        uri.port in listOf(-1, 443) && uri.rawAuthority in listOf("dash.cloudflare.com", "dash.cloudflare.com:443") &&
        uri.rawPath == "/oauth2/auth" && uri.rawFragment == null)
    val returnUrl = value.getString("return_url")
    require(cloudflareReturnUrl(returnUrl))
    return CloudflareStart(cloudflareAttemptId(value.getString("id")), authorization, returnUrl, cloudflareUnsigned(value, "expires_at"))
}

internal data class CloudflareRecordDraft(val name: String, val type: String = "TXT",
    val content: String = "", val ttl: String = "1", val priority: String = "0", val proxied: Boolean = false,
    val flags: String = "0", val tag: String = "issue", val value: String = "", val originalProxy: Boolean? = null) {
    constructor(record: CloudflareDnsRecord) : this(record.name, record.type, record.content, record.ttl.toString(),
        (record.priority ?: 0).toString(), record.proxied == true, (record.data?.flags ?: 0).toString(),
        record.data?.tag ?: "", record.data?.value ?: "", record.proxied)

    fun input(): CloudflareDnsRecordInput {
        val seconds = ttl.toInt().also { require(it == 1 || it in 30..86400) }
        val preference = if (type == "MX") priority.toInt().also { require(it in 0..65535) } else null
        val data = if (type == "CAA") CloudflareCaaData(flags.toInt().also { require(it in 0..255) }, tag, value) else null
        val encoded = data?.let { "${it.flags} ${it.tag} \"" + it.value.replace("\\", "\\\\").replace("\"", "\\\"") + "\"" } ?: content
        val address = type in listOf("A", "AAAA", "CNAME")
        return CloudflareDnsRecordInput(name, type, encoded, if (address && proxied) 1 else seconds,
            if (address) proxied else originalProxy, preference, data)
    }
}

internal enum class CloudflareReturnResult { Received, Denied, Failed }
internal class CloudflareReturn(val returnUrl: String, val accountId: String, val claimId: String, val result: CloudflareReturnResult) {
    companion object {
        fun parse(value: String): CloudflareReturn? = runCatching {
            require(value.length <= 4096)
            val uri = URI(value)
            require(uri.rawFragment == null)
            val returnUrl = "${uri.scheme}://${uri.rawAuthority}${uri.rawPath}"
            require(cloudflareReturnUrl(returnUrl))
            val pairs = requireNotNull(uri.rawQuery).split('&').map { part ->
                val split = part.split('=', limit = 2)
                require(split.size == 2)
                split[0] to java.net.URLDecoder.decode(split[1], "UTF-8")
            }
            require(pairs.size == 3 && pairs.map { it.first }.toSet() == setOf("target_account_id", "claim_id", "result"))
            val fields = pairs.toMap()
            val account = fields.getValue("target_account_id")
            require(account.isNotBlank() && account.length <= 128 && account.none { it.isISOControl() })
            val result = when (fields.getValue("result")) {
                "received" -> CloudflareReturnResult.Received
                "denied" -> CloudflareReturnResult.Denied
                "failed" -> CloudflareReturnResult.Failed
                else -> error("Invalid Cloudflare return result")
            }
            CloudflareReturn(returnUrl, account, cloudflareClaimId(fields.getValue("claim_id")), result)
        }.getOrNull()
    }
}
