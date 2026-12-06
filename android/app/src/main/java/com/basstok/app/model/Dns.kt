package com.basstok.app.model

import org.json.JSONArray
import org.json.JSONObject
import java.math.BigInteger


internal sealed interface DnsData {
    data class A(val address: String) : DnsData
    data class AAAA(val address: String) : DnsData
    data class CNAME(val target: String) : DnsData
    data class MX(val preference: Int, val exchange: String) : DnsData
    data class TXT(val strings: List<String>) : DnsData
    data class CAA(val flags: Int, val tag: String, val value: String) : DnsData
    data class NS(val target: String) : DnsData
    data class SOA(val primary: String, val mailbox: String, val serial: Long, val refresh: Long,
        val retry: Long, val expire: Long, val minimum: Long) : DnsData
}

internal data class DnsRecord(val owner: String, val ttl: Long, val data: DnsData)

internal data class DomainRegistrationPrice(val years: Int, val currency: String, val registration: String, val renewal: String)
internal enum class DomainPremium { Yes, No, Unknown }
internal data class DomainAvailability(val domain: String, val available: Boolean, val premium: DomainPremium,
    val prices: List<DomainRegistrationPrice>)

internal fun domainAvailability(value: JSONObject, requested: String): DomainAvailability {
    val domain = value.get("domain") as? String ?: error("Invalid domain")
    require(domain == requested.lowercase(java.util.Locale.ROOT).removeSuffix(".") && dnsName(domain))
    val available = value.get("available") as? Boolean ?: error("Invalid availability")
    val premium = when (value.get("premium") as? String) {
        "yes" -> DomainPremium.Yes; "no" -> DomainPremium.No; "unknown" -> DomainPremium.Unknown
        else -> error("Invalid premium status")
    }
    val entries = value.getJSONArray("prices")
    require(entries.length() <= 10 && (!available || entries.length() > 0))
    fun amount(price: JSONObject, name: String): String = (price.get(name) as? String ?: error("Invalid price")).also {
        require(it.length in 1..24 && it.matches(Regex("[0-9]+(?:\\.[0-9]+)?")))
    }
    val prices = List(entries.length()) { index ->
        val price = entries.getJSONObject(index)
        val years = price.get("years") as? Int ?: error("Invalid term")
        val currency = price.get("currency") as? String ?: error("Invalid currency")
        require(years in 1..10 && currency == "USD")
        DomainRegistrationPrice(years, currency, amount(price, "registration_price"), amount(price, "renewal_price"))
    }
    require(prices.map { it.years }.distinct().size == prices.size)
    return DomainAvailability(domain, available, premium, prices)
}
internal enum class DnsHosting { Native, Cloudflare }
internal enum class DnsClaimState { Pending, Verified, Prepared, Published }
internal data class DnsClaim(val id: String, val apex: String, val generation: ULong,
    val state: DnsClaimState, val verificationRecord: String, val verificationValue: String)
internal data class DnsZone(val id: String, val apex: String, val generation: ULong,
    val revision: ULong, val hosting: DnsHosting, val records: List<DnsRecord>)
internal data class DnsState(val claims: List<DnsClaim>, val nameservers: List<String>, val zones: List<DnsZone>)

internal data class EmailDnsRecord(val name: String, val type: String, val value: String, val priority: Int? = null) {
    fun requestBody(claim: DnsClaim): JSONObject = JSONObject().put("claim_id", claim.id)
        .put("generation", BigInteger(claim.generation.toString())).put("record", JSONObject()
            .put("name", name).put("type", type).put("value", value).put("priority", priority))
}
internal enum class EmailDnsObservation(val wire: String, val message: String) {
    Matched("matched", "The expected record was found."),
    NotFound("not_found", "No matching record type was found at this exact name."),
    Different("different", "Records were found, but their values differ."),
    Unavailable("unavailable", "DNS could not be checked. Try again later.");

    companion object {
        fun parse(value: JSONObject): EmailDnsObservation = entries.single { it.wire == value.getString("status") }
    }
}

internal fun dnsResponse(text: String): JSONObject {
    var quoted = false
    var escaped = false
    var offset = 0
    return JSONObject(buildString(text.length) {
        while (offset < text.length) {
            val character = text[offset]
            if (!quoted && (character in '0'..'9' || character == '-')) {
                val start = offset++
                while (offset < text.length && text[offset] in "0123456789.eE+-") offset++
                val number = text.substring(start, offset)
                if (number.length >= 19 && number.all { it in '0'..'9' }) append('"').append(number).append('"') else append(number)
            } else {
                append(character); offset++
                if (escaped) escaped = false
                else if (quoted && character == '\\') escaped = true
                else if (character == '"') quoted = !quoted
            }
        }
    })
}

internal fun DnsData.json(): JSONObject = JSONObject().apply {
    put("type", type)
    when (val record = this@json) {
        is DnsData.A -> put("address", record.address)
        is DnsData.AAAA -> put("address", record.address)
        is DnsData.CNAME -> put("target", record.target)
        is DnsData.NS -> put("target", record.target)
        is DnsData.MX -> { put("preference", record.preference); put("exchange", record.exchange) }
        is DnsData.TXT -> put("strings", JSONArray(record.strings))
        is DnsData.CAA -> { put("flags", record.flags); put("tag", record.tag); put("value", record.value) }
        is DnsData.SOA -> {
            put("primary", record.primary); put("mailbox", record.mailbox); put("serial", record.serial)
            put("refresh", record.refresh); put("retry", record.retry); put("expire", record.expire); put("minimum", record.minimum)
        }
    }
}

internal val DnsData.type: String get() = when (this) {
    is DnsData.A -> "A"; is DnsData.AAAA -> "AAAA"; is DnsData.CNAME -> "CNAME"; is DnsData.MX -> "MX"
    is DnsData.TXT -> "TXT"; is DnsData.CAA -> "CAA"; is DnsData.NS -> "NS"; is DnsData.SOA -> "SOA"
}
internal val DnsData.values: List<String> get() = when (this) {
    is DnsData.A -> listOf(address); is DnsData.AAAA -> listOf(address)
    is DnsData.CNAME -> listOf(target); is DnsData.NS -> listOf(target)
    is DnsData.MX -> listOf(exchange, preference.toString())
    is DnsData.TXT -> strings
    is DnsData.CAA -> listOf(value, tag, flags.toString())
    is DnsData.SOA -> listOf(primary, mailbox, serial.toString(), refresh.toString(), retry.toString(), expire.toString(), minimum.toString())
}
internal fun dnsRecord(value: JSONObject): DnsRecord {
    val data = value.getJSONObject("data")
    val decoded = when (data.getString("type")) {
        "A" -> DnsData.A(data.getString("address"))
        "AAAA" -> DnsData.AAAA(data.getString("address"))
        "CNAME" -> DnsData.CNAME(data.getString("target"))
        "NS" -> DnsData.NS(data.getString("target"))
        "MX" -> DnsData.MX(data.getInt("preference"), data.getString("exchange"))
        "TXT" -> DnsData.TXT(data.getJSONArray("strings").let { strings -> List(strings.length()) { strings.getString(it) } })
        "CAA" -> DnsData.CAA(data.getInt("flags"), data.getString("tag"), data.getString("value"))
        "SOA" -> DnsData.SOA(data.getString("primary"), data.getString("mailbox"), data.getLong("serial"),
            data.getLong("refresh"), data.getLong("retry"), data.getLong("expire"), data.getLong("minimum"))
        else -> error("Unsupported DNS type")
    }
    return DnsRecord(value.getString("owner"), value.getLong("ttl"), decoded).also { require(it.valid()) }
}
internal fun dnsZone(value: JSONObject) = DnsZone(value.getString("id"), value.getString("apex"),
    value.getString("generation").toULong(), value.getString("revision").toULong(),
    when (value.getString("hosting")) { "native" -> DnsHosting.Native; "cloudflare" -> DnsHosting.Cloudflare; else -> error("Unsupported DNS hosting") },
    value.getJSONArray("records").let { records -> require(records.length() in 1..4096); List(records.length()) { dnsRecord(records.getJSONObject(it)) } })


internal data class CloudflareNativePreview(val sourceRevision: String, val zone: DnsZone)
internal fun cloudflareNativePreview(value: JSONObject, claim: DnsClaim): CloudflareNativePreview {
    val revision = value.getString("source_revision")
    val zone = dnsZone(value.getJSONObject("zone"))
    require(revision.matches(Regex("[0-9a-f]{64}")) && zone.id == claim.id && zone.apex == claim.apex &&
        zone.generation == claim.generation && zone.revision == 1uL && zone.hosting == DnsHosting.Native &&
        zone.records.size <= 109)
    return CloudflareNativePreview(revision, zone)
}

internal fun dnsClaims(value: JSONObject): List<DnsClaim> = value.getJSONArray("claims").let { claims ->
    require(claims.length() <= 4)
    List(claims.length()) { index -> claims.getJSONObject(index).let {
        DnsClaim(it.getString("id"), it.getString("apex"), it.getString("generation").toULong(),
            when (it.getString("state")) { "pending" -> DnsClaimState.Pending; "verified" -> DnsClaimState.Verified; "prepared" -> DnsClaimState.Prepared; "published" -> DnsClaimState.Published; else -> error("Unsupported DNS claim") },
            it.getString("verification_record"), it.getString("verification_value"))
    } }
}

internal fun dnsName(value: String, root: Boolean = false): Boolean {
    if (root && value == ".") return true
    val name = value.removeSuffix(".")
    return name.length in 1..253 && name.split('.').withIndex().all { (index, label) ->
        label.length in 1..63 && (index == 0 && label == "*" || label.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' })
    }
}
internal fun DnsRecord.valid(): Boolean {
    if (!dnsName(owner) || ttl !in 0..2147483647L) return false
    return when (val record = data) {
        is DnsData.A -> record.address.split('.').let { parts -> parts.size == 4 && parts.all { part ->
            part.isNotEmpty() && part.length <= 3 && part.all { it in '0'..'9' } && (part.length == 1 || part.first() != '0') && (part.toIntOrNull() ?: 256) <= 255 } }
        is DnsData.AAAA -> record.address.length in 2..45 && ':' in record.address &&
            record.address.all { it in "0123456789abcdefABCDEF:." } && runCatching { java.net.InetAddress.getByName(record.address) }.isSuccess
        is DnsData.CNAME -> dnsName(record.target)
        is DnsData.NS -> dnsName(record.target)
        is DnsData.MX -> record.preference in 0..65535 && dnsName(record.exchange, true) && (record.exchange != "." || record.preference == 0)
        is DnsData.TXT -> record.strings.size in 1..16 && record.strings.all { it.toByteArray(Charsets.UTF_8).size <= 255 }
        is DnsData.CAA -> record.flags in listOf(0, 128) && record.tag.length in 1..255 &&
            record.tag.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' } && record.value.toByteArray(Charsets.UTF_8).size + record.tag.length + 2 <= 4096
        is DnsData.SOA -> dnsName(record.primary) && dnsName(record.mailbox) &&
            listOf(record.serial, record.refresh, record.retry, record.expire).all { it in 0..4294967295L } && record.minimum in 0..2147483647L
    }
}

internal fun dnsRecordsBody(key: String, version: ULong, records: List<DnsRecord>): JSONObject {
    require(key == "revision" || key == "generation")
    require(version > 0uL && records.size in 1..4096 && records.all { it.valid() })
    return JSONObject().put(key, BigInteger(version.toString())).put("records", JSONArray(records.map {
        JSONObject().put("owner", it.owner).put("ttl", it.ttl).put("data", it.data.json())
    })).also { require(it.toString().toByteArray(Charsets.UTF_8).size <= 1048576) }
}

internal data class DnsDraft(val id: String, val apex: String, val version: ULong, val publication: Boolean, val records: List<DnsRecord>) {
    fun body() = dnsRecordsBody(if (publication) "generation" else "revision", version, records)
    fun replacing(records: List<DnsRecord>): DnsDraft = copy(records = records).also { it.body() }
    companion object {
        fun edit(zone: DnsZone): DnsDraft {
            require(zone.hosting == DnsHosting.Native)
            return DnsDraft(zone.id, zone.apex, zone.revision, false, zone.records).also { it.body() }
        }
        fun publish(claim: DnsClaim, nameservers: List<String>): DnsDraft {
            require(claim.state == DnsClaimState.Verified && nameservers.isNotEmpty())
            return DnsDraft(claim.id, claim.apex, claim.generation, true,
                listOf(DnsRecord(claim.apex, 300, DnsData.SOA(nameservers.first(), "hostmaster.${claim.apex}", 1, 3600, 600, 1209600, 300))) +
                    nameservers.map { DnsRecord(claim.apex, 300, DnsData.NS(it)) }).also { it.body() }
        }
    }
}
