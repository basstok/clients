package com.basstok.app.model

import com.basstok.app.pickedPhoneNumber
import org.json.JSONObject
import java.security.MessageDigest
import java.util.UUID

// This is a read-only label for an exact
// history endpoint, not evidence of a callable destination or person identity.
internal data class PhoneContactLabel(val number: String, val name: String, val savedContactId: String?)
internal enum class PhoneNameSource(val priority: Int) {
    Endpoint(0), Source(1), Saved(2), Ambiguous(2), Device(3), Override(4)
}
internal data class PhoneNameEvidence(val number: String, val name: String, val source: PhoneNameSource, val savedContactId: String? = null) {
    fun label(): PhoneContactLabel? = if (source == PhoneNameSource.Endpoint || source == PhoneNameSource.Ambiguous) null
        else PhoneContactLabel(number, name, savedContactId)
}
internal data class PhoneContactContinuation(val cursor: String, val evidence: PhoneNameEvidence?, val visited: List<String>)
internal sealed interface PhoneContactSelection {
    data class Incomplete(val continuation: PhoneContactContinuation) : PhoneContactSelection
    data class Complete(val label: PhoneContactLabel?) : PhoneContactSelection
}

internal const val PhoneContactSelectionLimit = 2
// Exact recipient reads can traverse ten phased sources. Extra pages remain
// resumable in the owner-local window; no partial result becomes a label.
internal const val PhoneContactSelectionPages = 12
private val savedContactIdPattern = Regex("[0-9a-f]{32}")

internal data class PhoneContactPage(val evidence: PhoneNameEvidence?, val otherPhone: Boolean, val next: String?)

// Recipients pages can supply additional evidence for the same exact target.
// Match the existing closed server provenance precedence, not names or people.
private fun mergePhoneName(previous: PhoneNameEvidence?, supplied: PhoneNameEvidence?): PhoneNameEvidence? {
    if (previous == null || supplied == null) return previous ?: supplied
    require(previous.number == supplied.number)
    if (supplied.source.priority > previous.source.priority) return supplied
    if (previous.source.priority == 2 && supplied.source.priority == 2 &&
        (previous.source != supplied.source || previous.savedContactId != supplied.savedContactId))
        return previous.copy(source = PhoneNameSource.Ambiguous, savedContactId = null)
    return previous
}

internal fun advancePhoneContact(previous: PhoneContactContinuation?, page: PhoneContactPage): PhoneContactSelection {
    if (page.otherPhone) return PhoneContactSelection.Complete(null)
    val evidence = mergePhoneName(previous?.evidence, page.evidence)
    val next = page.next ?: return PhoneContactSelection.Complete(evidence?.label())
    val visited = previous?.visited.orEmpty()
    val fingerprint = MessageDigest.getInstance("SHA-256").digest(next.toByteArray()).joinToString("") { "%02x".format(it) }
    require(fingerprint !in visited)
    return PhoneContactSelection.Incomplete(PhoneContactContinuation(next, evidence, (visited + fingerprint).takeLast(32)))
}

internal fun phoneContactPage(json: JSONObject, owner: MemberIdentity, number: String): PhoneContactPage {
    require(validPhoneNumber(number))
    val items = json.getJSONArray("items")
    require(items.length() <= PhoneContactSelectionLimit)
    val continuation = json.optionalStrictString("next_cursor")
    if (continuation != null) require(continuation.toByteArray().size in 1..4096)
    var evidence: PhoneNameEvidence? = null
    var otherPhone = false
    for (index in 0 until items.length()) {
        val entry = items.getJSONObject(index)
        val target = entry.getJSONObject("target")
        val type = target.strictString("type")
        if (type != "phone") {
            require(type in setOf("email", "member", "saved_contact"))
            continue
        }
        val candidate = target.strictString("number")
        if (candidate != number) {
            if (validPhoneNumber(candidate)) otherPhone = true
            continue
        }
        val name = entry.getJSONObject("display_name")
        val text = name.strictString("text")
        require(text.toByteArray().size in 1..512 && text.isNotBlank() && text == text.trim() && text.none(Char::isISOControl))
        val source = name.getJSONObject("source")
        val supplied = when (source.strictString("type")) {
            "saved_contact" -> {
                require(memberIdentity(source.getJSONObject("owner")) == owner)
                val reasons = entry.getJSONArray("reasons")
                require(reasons.length() <= 7 && (0 until reasons.length()).any { reasons.getString(it) == "address_book" })
                val id = source.strictString("contact_id").also { require(savedContactIdPattern.matches(it)) }
                PhoneNameEvidence(number, text, PhoneNameSource.Saved, id)
            }
            "plain" -> PhoneNameEvidence(number, text, when (source.strictString("kind")) {
                "override" -> PhoneNameSource.Override
                "device" -> PhoneNameSource.Device
                "source" -> PhoneNameSource.Source
                "endpoint" -> PhoneNameSource.Endpoint
                else -> error("Unknown contact name provenance")
            })
            "ambiguous" -> PhoneNameEvidence(number, text, PhoneNameSource.Ambiguous)
            else -> error("Unknown contact name provenance")
        }
        evidence = mergePhoneName(evidence, supplied)
    }
    return PhoneContactPage(evidence, otherPhone, continuation)
}

internal data class PhoneContactPoint(val photoAssetId: String?)

internal fun phoneContactPoint(json: JSONObject, label: PhoneContactLabel): PhoneContactPoint? {
    val expected = requireNotNull(label.savedContactId)
    require(savedContactIdPattern.matches(expected))
    json.requiredLong("revision", minimum = 0)
    // The point is reached only through the exact current owner saved reference.
    val record = json.getJSONObject("contact")
    require(record.strictString("id") == expected)
    val details = record.getJSONObject("details")
    val phones = details.optJSONArray("phones")
    if (phones == null) return null
    require(phones.length() <= 64)
    val exact = (0 until phones.length()).map { phones.getJSONObject(it).strictString("value") }
        .any { pickedPhoneNumber(it) == label.number }
    if (!exact) return null
    val photo = details.optJSONObject("photo") ?: return PhoneContactPoint(null)
    val assetId = when (photo.strictString("type")) {
        "none" -> null
        "asset" -> photo.getJSONObject("asset").strictString("id").also {
            require(UUID.fromString(it).toString() == it)
        }
        else -> error("Unknown saved contact photo")
    }
    return PhoneContactPoint(assetId)
}
