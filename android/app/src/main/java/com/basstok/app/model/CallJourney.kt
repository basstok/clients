package com.basstok.app.model

import org.json.JSONObject

enum class CallEndpointState { unjoined, this_session, other_session }


internal fun qualifiedCall(value: JSONObject): BasstokCall {
    val participants = value.getJSONArray("participants")
    require(participants.length() in 2..8)
    val people = List(participants.length()) { index ->
        val item = participants.getJSONObject(index)
        val member = memberIdentity(item.getJSONObject("member"))
        val endpoint = if (item.has("endpoint_id")) item.strictString("endpoint_id") else null
        val joined = item.requiredBoolean("joined")
        require(!joined || endpoint != null)
        require(endpoint == null || communicationDigest.matches(endpoint))
        CallParticipant(member.memberId, item.strictString("display_name"), joined,
            item.requiredInt("outbound_kbps", minimum = 0, maximum = 100_000), member.accountId, endpoint)
    }
    require(people.distinctBy { it.accountId to it.memberId }.size == people.size)
    val startedBy = memberIdentity(value.getJSONObject("started_by"))
    require(people.any { it.memberId == startedBy.memberId && it.accountId == startedBy.accountId })
    val consent = value.getJSONArray("recording_consented_members")
    require(consent.length() <= people.size)
    val signals = value.getJSONArray("signals")
    require(signals.length() <= 1024)
    val recordingRequester = value.optJSONObject("recording_requested_by")?.let(::memberIdentity)
    return BasstokCall(
        id = value.strictString("id").also { require(validCommunicationReference(it)) },
        ownerAccountId = value.strictString("owner_account_id"),
        startedByMemberId = startedBy.memberId,
        startedByAccountId = startedBy.accountId,
        media = CallMedia.fromWire(value.strictString("media")),
        status = CallStatus.fromWire(value.strictString("status")),
        endpointState = CallEndpointState.valueOf(value.strictString("endpoint_state")),
        recordingStatus = CallRecordingStatus.fromWire(value.strictString("recording_status")),
        recordingRequestedByMemberId = recordingRequester?.memberId,
        recordingConsentedMemberIds = List(consent.length()) { i ->
            memberIdentity(consent.getJSONObject(i)).memberId
        },
        participants = people,
        signals = List(signals.length()) { index ->
            val signal = signals.getJSONObject(index)
            CallSignal(
                signal.strictString("id"), signal.requiredLong("sequence", minimum = 1),
                memberIdentity(signal.getJSONObject("from")).memberId,
                memberIdentity(signal.getJSONObject("to")).memberId,
                CallSignalKind.fromWire(signal.strictString("kind")),
                signal.optionalStrictString("session_description"), signal.optionalStrictString("candidate"),
                signal.optionalStrictString("sdp_mid"), if (signal.isNull("sdp_m_line_index")) null else signal.requiredInt("sdp_m_line_index", minimum = 0),
                signal.strictString("from_endpoint_id"), signal.strictString("to_endpoint_id"),
            )
        },
        createdAt = value.strictString("created_at"),
        expiresAt = value.strictString("expires_at"),
    )
}
