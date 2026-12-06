package com.basstok.app.model

import org.json.JSONObject
import java.time.Instant
import java.util.UUID

internal sealed interface PhoneSelection {
    data object Managed : PhoneSelection
    data class Personal(val id: UUID, val connection: String) : PhoneSelection
    data class Shared(val id: UUID, val connection: String) : PhoneSelection
}

internal data class CallingLine(val selection: PhoneSelection, val label: String)

// A local choice is intent, never proof.
internal enum class CallerIdChoice(val wire: String) {
    Basstok("basstok"), VerifiedPersonal("verified_personal"),
}

internal enum class PersonalCallerIdStatus { VerificationRequired, Available, Unavailable }

internal fun validSponsoredCallerIdCode(code: String): Boolean = code.matches(Regex("[0-9]{5,6}"))
internal data class SponsoredCallerId(
    val basstokNumber: String, val personalNumber: String, val personalStatus: PersonalCallerIdStatus,
)

internal fun sponsoredCallerId(json: JSONObject): SponsoredCallerId? {
    if (json.strictString("type") != "caller_id_choice") return null
    val personal = json.getJSONObject("verified_personal")
    val basstok = json.strictString("basstok_number")
    val number = personal.strictString("number")
    require(validPhoneNumber(basstok) && validPhoneNumber(number) && basstok != number)
    val status = when (personal.strictString("status")) {
        "verification_required" -> PersonalCallerIdStatus.VerificationRequired
        "available" -> PersonalCallerIdStatus.Available
        "unavailable" -> PersonalCallerIdStatus.Unavailable
        else -> throw IllegalArgumentException("Invalid personal caller ID status")
    }
    return SponsoredCallerId(basstok, number, status)
}

internal sealed interface OutgoingPhoneIdentity {
    data object Provider : OutgoingPhoneIdentity
    data class Number(val value: String, val source: String) : OutgoingPhoneIdentity
}

internal fun outgoingPhoneIdentity(value: JSONObject): OutgoingPhoneIdentity =
    when (value.strictString("type")) {
        "provider_controlled" -> OutgoingPhoneIdentity.Provider
        "number" -> OutgoingPhoneIdentity.Number(value.strictString("number").also { require(validPhoneNumber(it)) },
            value.strictString("source").also { require(it in setOf("verified_personal", "assigned", "shared")) })
        else -> error("Unknown caller identity")
    }

internal data class PhonePreview(
    val id: String, val number: String, val selection: PhoneSelection,
    val identity: OutgoingPhoneIdentity, val available: Boolean,
    val callerId: CallerIdChoice? = null,
)

internal sealed interface PhonePrincipal {
    data class Personal(val memberId: String) : PhonePrincipal
    data class Shared(val id: UUID) : PhonePrincipal
}

internal fun phonePrincipal(value: JSONObject): PhonePrincipal = when (value.strictString("type")) {
    "personal" -> PhonePrincipal.Personal(value.strictString("member_id"))
    "shared" -> PhonePrincipal.Shared(UUID.fromString(value.strictString("line_id")))
    else -> error("Unknown phone authority")
}

internal fun phonePreview(json: JSONObject, number: String, selection: PhoneSelection,
                          callerId: CallerIdChoice? = null): PhonePreview {
    val route = json.getJSONObject("route")
    val connection = route.strictString("connection_id")
    val id = json.strictString("preview_id")
    require(validPhoneNumber(number) && json.strictString("number") == number &&
        communicationDigest.matches(id) && communicationDigest.matches(connection))
    val identity = outgoingPhoneIdentity(json.getJSONObject("outgoing_identity"))
    if (callerId != null) {
        require(selection == PhoneSelection.Managed && identity is OutgoingPhoneIdentity.Number &&
            identity.source == if (callerId == CallerIdChoice.VerifiedPersonal) "verified_personal" else "shared")
    }
    val allowance = json.getJSONObject("allowance")
    val available = when (selection) {
        PhoneSelection.Managed -> {
            require(route.strictString("type") in setOf("managed_number", "managed_shared") && !route.has("line_id"))
            require(allowance.strictString("type") == "basstok" && allowance.strictString("currency") == "USD")
            val usage = allowance.getJSONObject("usage")
            val seconds = allowance.requiredInt("maximum_connected_seconds", 0, 14400)
            val reconciled = !usage.requiredBoolean("reconciliation_required")
            val allowed = usage.requiredBoolean("call_allowance_available")
            reconciled && allowed && seconds > 0
        }
        is PhoneSelection.Personal, is PhoneSelection.Shared -> {
            val type: String
            val lineId: UUID
            val currentConnection: String
            when (selection) {
                is PhoneSelection.Personal -> { type = "private_line"; lineId = selection.id; currentConnection = selection.connection }
                is PhoneSelection.Shared -> { type = "shared_line"; lineId = selection.id; currentConnection = selection.connection }
                PhoneSelection.Managed -> error("Expected connected line")
            }
            require(route.strictString("type") == type && UUID.fromString(route.strictString("line_id")) == lineId &&
                connection == currentConnection && identity == OutgoingPhoneIdentity.Provider &&
                allowance.strictString("type") == "provider")
            true
        }
    }
    return PhonePreview(id, number, selection, identity, available, callerId)
}


internal sealed interface RecentCommunicationCall {
    val id: String
    val createdAt: Instant

    data class Telephone(override val id: String, override val createdAt: Instant, val number: String,
        val direction: PhoneCallDirection, val reason: PhoneCallEndReason?, val active: Boolean,
        val connectedSeconds: Int?, val principal: PhonePrincipal, val lineId: UUID?) : RecentCommunicationCall {
        val phoneNumber: String? get() {
            if (validPhoneNumber(number)) return number
            val address = when {
                number.startsWith("sip:") -> number.removePrefix("sip:")
                number.startsWith("sips:") -> number.removePrefix("sips:")
                else -> return null
            }
            val parts = address.split('@', limit = 3)
            return parts.first().takeIf { parts.size == 2 && validPhoneNumber(it) &&
                parts[1].isNotEmpty() && parts[1].all { char -> char in '!'..'~' && char !in "\"<>?#/\\" } }
        }
        val callbackNumber: String? get() = if (active) null else phoneNumber

        fun callbackLine(owner: MemberIdentity, lines: List<CallingLine>): CallingLine? = when (principal) {
            is PhonePrincipal.Personal -> if (principal.memberId != owner.memberId) null
                else if (lineId == null) null
                else lines.singleOrNull { (it.selection as? PhoneSelection.Personal)?.id == lineId }
            is PhonePrincipal.Shared -> lines.singleOrNull { (it.selection as? PhoneSelection.Shared)?.id == principal.id }
        }

        fun usesManagedLine(owner: MemberIdentity): Boolean =
            principal == PhonePrincipal.Personal(owner.memberId) && lineId == null

        val isMissed: Boolean get() = !active && direction == PhoneCallDirection.incoming && connectedSeconds == null &&
            (reason == PhoneCallEndReason.cancelled || reason == PhoneCallEndReason.timeout)
    }
    data class Basstok(override val id: String, override val createdAt: Instant, val ownerAccountId: String,
        val connectedPeople: List<String>, val status: String, val media: CallMedia, val direction: PhoneCallDirection) : RecentCommunicationCall
}

internal data class RecentCommunicationCalls(val items: List<RecentCommunicationCall>, val cursor: String?)

internal fun recentCommunicationCalls(value: JSONObject, previous: String?, owner: MemberIdentity): RecentCommunicationCalls {
    val items = value.getJSONArray("items")
    require(items.length() <= 50)
    val calls = List(items.length()) {
        val item = items.getJSONObject(it)
        val call = item.getJSONObject("call")
        val id = call.strictString("id")
        val created = Instant.parse(call.strictString("created_at"))
        when (item.strictString("route")) {
            "phone" -> {
                val principal = phonePrincipal(call.getJSONObject("owner"))
                require(principal !is PhonePrincipal.Personal || principal.memberId == owner.memberId)
                val lineId = call.optionalStrictString("line_id")?.let(UUID::fromString)
                require(principal !is PhonePrincipal.Shared || lineId == null || lineId == principal.id)
                val completion = call.optJSONObject("completion")
                val connected = completion?.takeIf { it.has("connected_seconds") && !it.isNull("connected_seconds") }?.let {
                    val seconds = (it.get("connected_seconds") as? Number)?.toString()?.toIntOrNull()
                    require(seconds != null && seconds in 0..14400)
                    seconds
                }
                RecentCommunicationCall.Telephone(id, created, call.strictString("remote_address"),
                    PhoneCallDirection.valueOf(call.strictString("direction")),
                    completion?.let { PhoneCallEndReason.valueOf(it.strictString("reason")) },
                    item.requiredBoolean("active"), connected, principal, lineId)
            }
            "basstok" -> {
                val people = call.getJSONArray("participants")
                require(people.length() in 2..8)
                val participants = (0 until people.length()).map { people.getJSONObject(it) }.map { person ->
                    memberIdentity(person.getJSONObject("member")) to person.strictString("display_name")
                }
                val starter = memberIdentity(call.getJSONObject("started_by"))
                require(participants.map { it.first }.distinct().size == participants.size &&
                    participants.any { it.first == owner } && participants.any { it.first == starter })
                val status = item.strictString("status").also { require(it in setOf("ringing", "live", "ended", "interrupted")) }
                val callAccount = call.strictString("owner_account_id").also {
                    require(it.isNotBlank() && it.toByteArray().size <= 256 && it.none(Char::isISOControl))
                }
                RecentCommunicationCall.Basstok(id, created, callAccount, participants.filter { it.first != owner }.map { it.second },
                    status, CallMedia.fromWire(call.strictString("media")),
                    if (starter == owner) PhoneCallDirection.outgoing else PhoneCallDirection.incoming)
            }
            else -> error("Unknown call route")
        }
    }
    require(calls.distinctBy { call -> when (call) {
        is RecentCommunicationCall.Telephone -> "phone" to call.id
        is RecentCommunicationCall.Basstok -> "basstok/${call.ownerAccountId}" to call.id
    } }.size == calls.size)
    return RecentCommunicationCalls(calls, boundedContinuation(value.optionalStrictString("next_cursor"), previous))
}


// Private carrier records
// remain distinct from Chat Messages and their owner-qualified Assets.
internal enum class PrivatePhoneHistory(val wire: String) { Texts("phone_texts"), Faxes("phone_faxes") }
internal const val MaximumPrivateFaxPdfBytes = 16 * 1024 * 1024 + 64 * 1024

internal sealed interface PrivatePhoneReceipt {
    val id: String
    val createdAt: Instant
    val identity: String
    val direction: PhoneCallDirection
    val status: String
    val kind: PrivatePhoneHistory

    data class Text(override val id: String, override val createdAt: Instant,
        val sms: MessageSms) : PrivatePhoneReceipt {
        override val direction get() = PhoneCallDirection.valueOf(sms.direction)
        override val identity get() = if (direction == PhoneCallDirection.incoming) sms.from else sms.to
        override val status get() = sms.status
        override val kind get() = PrivatePhoneHistory.Texts
    }
    data class Fax(override val id: String, override val createdAt: Instant,
        val fax: MessageFax, val document: Asset) : PrivatePhoneReceipt {
        override val direction get() = PhoneCallDirection.valueOf(fax.direction)
        override val identity get() = if (direction == PhoneCallDirection.incoming) fax.from else fax.to
        override val status get() = fax.status
        override val kind get() = PrivatePhoneHistory.Faxes
        init {
            require(document.mediaType == "application/pdf" && document.size in 1L..MaximumPrivateFaxPdfBytes.toLong() &&
                communicationDigest.matches(document.sha256) && validCommunicationReference(document.id))
        }
    }
}

internal data class PrivatePhoneReceipts(val items: List<PrivatePhoneReceipt>, val before: ULong?)

internal fun privatePhoneReceipt(value: JSONObject, owner: MemberIdentity, kind: PrivatePhoneHistory): PrivatePhoneReceipt {
    require(phonePrincipal(value.getJSONObject("owner")) == PhonePrincipal.Personal(owner.memberId))
    val id = value.strictString("id").also { require(UUID.fromString(it).toString() == it) }
    val created = Instant.parse(value.strictString("created_at"))
    return when (kind) {
        PrivatePhoneHistory.Texts -> value.getJSONObject("sms").let { sms ->
            require(sms.strictString("service") in setOf("basstok", "connected"))
            PrivatePhoneReceipt.Text(id, created, messageSms(sms))
        }
        PrivatePhoneHistory.Faxes -> PrivatePhoneReceipt.Fax(id, created, messageFax(value.getJSONObject("fax")),
            asset(value.getJSONObject("document")))
    }
}
