package com.basstok.app.api

import com.basstok.app.model.*
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

internal val BasstokCall.apiPath: String get() = "/api/v1/calls/${BasstokEndpoint.pathSegment(id)}"
internal val BasstokCall.apiQuery: Map<String, String> get() = mapOf("owner_account_id" to ownerAccountId)

internal suspend fun BasstokApi.nativeCalls(owner: MemberIdentity): List<BasstokCall> {
    val response = requestArray("/api/v1/calls", auth = true)
    require(response.length() <= 32)
    return List(response.length()) { qualifiedCall(response.getJSONObject(it)) }.filter {
        it.participants.any { person -> person.accountId == owner.accountId && person.memberId == owner.memberId } &&
            it.participants.distinctBy(CallParticipant::memberId).size == it.participants.size
    }
}

internal suspend fun BasstokApi.startNativeCall(
    owner: MemberIdentity, people: List<MemberIdentity>, media: CallMedia, outboundKbps: Int,
): BasstokCall {
    require(people.distinct().size == people.size && owner in people &&
        people.size in 2..(if (media == CallMedia.Video) 4 else 8))
    val id = UUID.randomUUID().toString()
    val body = JSONObject().put("id", id).put("participants", JSONArray(people.map(MemberIdentity::json)))
        .put("media", media.wire).put("outbound_kbps", outboundKbps)
    return qualifiedCall(request("/api/v1/calls", method = "POST", auth = true, body = body, expectedStatus = 201))
        .also { require(it.id == id && it.ownerAccountId == owner.accountId && it.endpointState == CallEndpointState.this_session) }
}

internal suspend fun BasstokApi.nativeCall(current: BasstokCall): BasstokCall =
    checkedCall(current, request(current.apiPath, query = current.apiQuery, auth = true))

internal suspend fun BasstokApi.joinNativeCall(
    current: BasstokCall, expectedEndpoint: String?, outboundKbps: Int,
): BasstokCall {
    val body = JSONObject().put("outbound_kbps", outboundKbps).put("expected_endpoint_id", expectedEndpoint ?: JSONObject.NULL)
    return checkedCall(current, request("${current.apiPath}/participants/me", method = "PUT",
        query = current.apiQuery, auth = true, body = body))
}

internal suspend fun BasstokApi.leaveNativeCall(current: BasstokCall, endpoint: String?) {
    val departure = if (endpoint == null) mapOf("endpoint_state" to "unjoined") else mapOf("endpoint_id" to endpoint)
    request("${current.apiPath}/participants/me", method = "DELETE", query = current.apiQuery + departure,
        auth = true, expectBody = false)
}

internal suspend fun BasstokApi.signalNativeCall(
    current: BasstokCall, source: String, peer: CallParticipant, kind: CallSignalKind,
    sessionDescription: String?, candidate: String?, sdpMid: String?, sdpMLineIndex: Int?,
): BasstokCall {
    val target = requireNotNull(peer.endpointId)
    val body = JSONObject().put("id", newSessionToken()).put("kind", kind.wire)
        .put("to", MemberIdentity(peer.accountId, peer.memberId).json())
        .put("from_endpoint_id", source).put("to_endpoint_id", target)
        .put("session_description", sessionDescription).put("candidate", candidate)
        .put("sdp_mid", sdpMid).put("sdp_m_line_index", sdpMLineIndex)
    return checkedCall(current, request("${current.apiPath}/signals", method = "POST", query = current.apiQuery,
        auth = true, body = body))
}

internal suspend fun BasstokApi.nativeCallRecordingConsent(current: BasstokCall, endpoint: String, accepted: Boolean): BasstokCall =
    checkedCall(current, request("${current.apiPath}/recording-consent", method = "PUT",
        query = current.apiQuery, auth = true, body = JSONObject().put("accepted", accepted).put("endpoint_id", endpoint)))

private fun checkedCall(current: BasstokCall, wire: JSONObject): BasstokCall = qualifiedCall(wire).also {
    require(it.id == current.id && it.ownerAccountId == current.ownerAccountId &&
        it.participants.distinctBy(CallParticipant::memberId).size == it.participants.size)
}
