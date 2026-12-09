package com.basstok.app.api

import com.basstok.app.model.*
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.net.SocketTimeoutException
import java.util.UUID
import kotlin.random.Random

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

internal suspend fun BasstokApi.nativeCall(
    current: BasstokCall,
    requireCurrent: () -> Unit = {},
): BasstokCall = retryCallRequest(requireCurrent) {
    checkedCall(current, request(current.apiPath, query = current.apiQuery, auth = true))
}

internal class CallIceServer(val urls: List<String>, val username: String, val credential: String)
internal class CallIceConfiguration(val iceServers: List<CallIceServer>, val expiresInSeconds: Int?)

private val turnUrl = Regex("turns?:[a-z0-9.-]+:[0-9]{1,5}\\?transport=(udp|tcp)")
private val turnUsername = Regex("[0-9]{1,19}:[A-Za-z0-9_-]{43}")
private val turnCredential = Regex("[A-Za-z0-9+/]{27}=")

internal suspend fun BasstokApi.nativeCallIce(current: BasstokCall, endpoint: String): CallIceConfiguration {
    val response = request("${current.apiPath}/ice-servers", query = current.apiQuery + ("endpoint_id" to endpoint),
        auth = true, maximumResponseBytes = 2048, responseTimeoutMillis = 5_000)
    val servers = response.getJSONArray("ice_servers")
    if (servers.length() == 0) {
        require(!response.has("expires_at") && !response.has("expires_in_seconds"))
        return CallIceConfiguration(emptyList(), null)
    }
    require(servers.length() == 1)
    val lifetime = response.requiredInt("expires_in_seconds", minimum = 1, maximum = 600)
    val expiry = response.requiredLong("expires_at", minimum = 1)
    val server = servers.getJSONObject(0)
    val urls = server.getJSONArray("urls")
    require(urls.length() in 1..2)
    val endpoints = List(urls.length()) { urls.get(it) as String }
    require(endpoints.distinct().size == endpoints.size &&
        endpoints.all { it.length <= 290 && turnUrl.matches(it) })
    val username = server.strictString("username")
    val credential = server.strictString("credential")
    require(turnUsername.matches(username) && username.startsWith("$expiry:") && turnCredential.matches(credential))
    return CallIceConfiguration(listOf(CallIceServer(endpoints, username, credential)), lifetime)
}

internal suspend fun BasstokApi.observeNativeCallMedia(current: BasstokCall, endpoint: String, peer: String) {
    val body = JSONObject().put("endpoint_id", endpoint).put("peer_endpoint_id", peer)
    request("${current.apiPath}/media", query = current.apiQuery, method = "POST", body = body, auth = true,
        expectBody = false, expectedStatus = 204, responseTimeoutMillis = 5_000)
}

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
    requireCurrent: () -> Unit = {},
): BasstokCall {
    require(peer.joined)
    val target = requireNotNull(peer.endpointId)
    val body = JSONObject().put("id", newSessionToken()).put("kind", kind.wire)
        .put("to", MemberIdentity(peer.accountId, peer.memberId).json())
        .put("from_endpoint_id", source).put("to_endpoint_id", target)
        .put("session_description", sessionDescription).put("candidate", candidate)
        .put("sdp_mid", sdpMid).put("sdp_m_line_index", sdpMLineIndex)
    return retryCallRequest(requireCurrent) {
        checkedCall(current, request("${current.apiPath}/signals", method = "POST", query = current.apiQuery,
            auth = true, body = body))
    }
}

// The caller-owned fence and immutable request
// keep a contended read or signal bound to its original Call and endpoint.
private suspend fun retryCallRequest(
    requireCurrent: () -> Unit,
    request: suspend () -> BasstokCall,
): BasstokCall {
    suspend fun attempt(): BasstokCall {
        currentCoroutineContext().ensureActive()
        requireCurrent()
        val result = request()
        currentCoroutineContext().ensureActive()
        requireCurrent()
        return result
    }
    return withTimeoutOrNull(8_000) {
        repeat(2) {
            try {
                return@withTimeoutOrNull attempt()
            } catch (failure: ApiFailure) {
                if (failure.status != 409 || failure.code != "call_update_in_progress" || !failure.retryable ||
                    (failure.retryAfterSeconds ?: 1L) != 1L) throw failure
                requireCurrent()
                // Spread simultaneous requests so they do not contend again at once.
                delay(Random.nextLong(1_000, 1_251))
            }
        }
        attempt()
    } ?: throw SocketTimeoutException("Call request timed out")
}

internal suspend fun BasstokApi.nativeCallRecordingConsent(current: BasstokCall, endpoint: String, accepted: Boolean): BasstokCall =
    checkedCall(current, request("${current.apiPath}/recording-consent", method = "PUT",
        query = current.apiQuery, auth = true, body = JSONObject().put("accepted", accepted).put("endpoint_id", endpoint)))

private fun checkedCall(current: BasstokCall, wire: JSONObject): BasstokCall = qualifiedCall(wire).also {
    require(it.id == current.id && it.ownerAccountId == current.ownerAccountId &&
        it.participants.distinctBy(CallParticipant::memberId).size == it.participants.size)
}
