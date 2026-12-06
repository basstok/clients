package com.basstok.app.api

import com.basstok.app.model.*
import org.json.JSONObject
import java.util.UUID

internal suspend fun BasstokApi.recentCommunicationCalls(owner: MemberIdentity, cursor: String? = null) =
    recentCommunicationCalls(request("/api/v1/calls/history", auth = true,
        query = mapOf("limit" to 50, "cursor" to cursor)), cursor, owner)

internal suspend fun BasstokApi.callingLines(owner: MemberIdentity): List<CallingLine> {
    val privateLines = requestArray("/api/v1/phone-lines", auth = true)
    require(privateLines.length() <= 32)
    val personal = (0 until privateLines.length()).mapNotNull { index ->
        val line = privateLines.getJSONObject(index)
        require(phonePrincipal(line.getJSONObject("owner")) == PhonePrincipal.Personal(owner.memberId))
        val voice = line.optJSONObject("calling") ?: return@mapNotNull null
        val connection = voice.strictString("connection_id")
        require(communicationDigest.matches(connection))
        CallingLine(PhoneSelection.Personal(UUID.fromString(line.strictString("id")), connection), voice.strictString("address"))
    }
    val shared = try {
        request("/api/v1/shared-calling", auth = true).getJSONArray("lines")
    } catch (error: ApiFailure) {
        // This optional Account capability has its own Team admission.
        if (error.status != 403 && error.status != 404) throw error
        org.json.JSONArray()
    }
    require(shared.length() <= 32)
    return personal + List(shared.length()) { index ->
        val line = shared.getJSONObject(index)
        val connection = line.strictString("connection_id")
        require(communicationDigest.matches(connection))
        CallingLine(PhoneSelection.Shared(UUID.fromString(line.strictString("id")), connection), line.strictString("address"))
    }
}

internal fun Throwable.callerIdUnavailable(): Boolean =
    this is ApiFailure && status == 409 && code == "caller_id_unavailable"

internal suspend fun BasstokApi.sponsoredCallerId(): SponsoredCallerId? =
    sponsoredCallerId(request("/api/v1/account/calling/identity", auth = true))

internal suspend fun BasstokApi.phonePreview(number: String, selection: PhoneSelection,
                                            callerId: CallerIdChoice? = null): PhonePreview {
    require(validPhoneNumber(number))
    require(callerId == null || selection == PhoneSelection.Managed)
    val query = when (selection) {
        PhoneSelection.Managed -> mapOf("number" to number)
        is PhoneSelection.Personal -> mapOf("number" to number, "line_id" to selection.id.toString())
        is PhoneSelection.Shared -> mapOf("number" to number, "shared_line_id" to selection.id.toString())
    }
    return phonePreview(request("/api/v1/phone-calls/preview",
        query = if (callerId == null) query else query + ("caller_id" to callerId.wire),
        auth = true), number, selection, callerId)
}

internal suspend fun BasstokApi.dialPreviewedPhone(preview: PhonePreview, memberId: String, attempt: UUID): PhoneCallAnswer {
    require(preview.available && validPhoneNumber(preview.number) && communicationDigest.matches(preview.id))
    require(preview.callerId == null || preview.selection == PhoneSelection.Managed)
    val body = JSONObject().put("number", preview.number).put("preview_id", preview.id).put("attempt_id", attempt.toString())
    val path: String
    val principal: PhonePrincipal
    val line: UUID?
    when (val selected = preview.selection) {
        PhoneSelection.Managed -> {
            path = "/api/v1/phone-calls"; principal = PhonePrincipal.Personal(memberId); line = null
            preview.callerId?.let { body.put("caller_id", it.wire) }
        }
        is PhoneSelection.Personal -> {
            path = "/api/v1/phone-lines/${selected.id}/calls"
            principal = PhonePrincipal.Personal(memberId)
            line = selected.id
            body.put("connection_id", selected.connection)
        }
        is PhoneSelection.Shared -> {
            path = "/api/v1/shared-calling/${selected.id}/calls"
            principal = PhonePrincipal.Shared(selected.id)
            line = null
        }
    }
    val value = request(path, method = "POST", auth = true, body = body)
    val call = value.getJSONObject("call")
    require(phonePrincipal(call.getJSONObject("owner")) == principal &&
        call.optionalStrictString("line_id")?.let(UUID::fromString) == line &&
        outgoingPhoneIdentity(call.getJSONObject("outgoing_identity")) == preview.identity &&
        call.strictString("remote_address") == preview.number && call.strictString("direction") == "outgoing")
    return phoneCallAnswer(value)
}
