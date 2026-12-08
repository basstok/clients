package com.basstok.app.api

import com.basstok.app.model.DirectRecipientInput
import com.basstok.app.model.MemberIdentity
import com.basstok.app.model.boundedContinuation
import com.basstok.app.model.memberIdentity
import com.basstok.app.model.optionalStrictString
import com.basstok.app.model.strictString
import com.basstok.app.secure.XmppEncrypted
import com.basstok.app.secure.XmppKey
import com.basstok.app.secure.XmppMaximumDevices
import com.basstok.app.secure.XmppMaximumRoomDevices
import com.basstok.app.secure.historyUnsigned
import com.basstok.app.secure.isXmppArchiveId
import org.json.JSONObject

internal data class XmppRecipient(val jid: String, val owner: MemberIdentity, val displayName: String)

internal data class XmppInboxEntry(val conversationId: String, val peer: MemberIdentity, val jid: String,
                                   val displayName: String?, val visibleThrough: ULong)

internal data class XmppInboxPage(val items: List<XmppInboxEntry>, val cursor: String?)

internal suspend fun BasstokApi.xmppInbox(owner: MemberIdentity, endpoint: XmppAccountEndpoint,
                                         cursor: String? = null): XmppInboxPage {
    require(endpoint.archiveInbox)
    val limit = 16
    val data = request("/api/v1/member-access/messages", auth = true, expectedStatus = 200,
        query = mapOf("section" to "encrypted_direct", "limit" to limit, "cursor" to cursor),
        maximumResponseBytes = 32 * 1024)
    require(memberIdentity(data.getJSONObject("owner")) == owner && data.getJSONArray("items").length() == 0)
    val array = data.getJSONArray("encrypted_direct")
    require(array.length() <= limit)
    val rows = List(array.length()) { index ->
        val row = array.getJSONObject(index)
        val conversation = row.strictString("conversation_id")
        val peer = row.getJSONObject("peer")
        val identity = memberIdentity(peer.getJSONObject("identity"))
        val jid = peer.strictString("jid")
        val displayName = peer.optionalStrictString("display_name")
        val position = row.strictString("visible_through")
        val through = requireNotNull(position.toULongOrNull())
        require(isXmppArchiveId(conversation) && identity.accountId != owner.accountId &&
            validHostedXmppJid(jid) && jid.substringAfter('@') == endpoint.host && jid != endpoint.jid &&
            (displayName == null || displayName.isNotBlank() && displayName.toByteArray().size <= 256 &&
                displayName.none(Char::isISOControl)) && through != 0uL && through.toString() == position)
        XmppInboxEntry(conversation, identity, jid, displayName, through)
    }
    require(rows.distinctBy(XmppInboxEntry::conversationId).size == rows.size)
    return XmppInboxPage(rows, boundedContinuation(data.optionalStrictString("next_cursor"), cursor))
}

internal suspend fun BasstokApi.xmppRecipient(input: DirectRecipientInput): XmppRecipient {
    val (field, value) = input.wire()
    val data = request("$XmppAccountPath/recipient", auth = true, query = mapOf(field to value),
        expectedStatus = 200, maximumResponseBytes = 4096)
    return XmppRecipient(data.strictString("jid"), memberIdentity(data.getJSONObject("identity")),
        data.strictString("display_name")).also { require(validHostedXmppJid(it.jid)) }
}

internal data class XmppAccepted(val id: String, val recordedAtMillis: Long?)

/** Resolve an exact sender-owned archive coordinate, with a typed ciphertext comparison. */
internal suspend fun BasstokApi.xmppAccepted(to: String, origin: String, expected: XmppEncrypted): XmppAccepted? {
    require(validHostedXmppJid(to) && origin.length in 1..128)
    val receipt = try {
        request("$XmppAccountPath/sent", auth = true, query = mapOf("to" to to, "origin_id" to origin),
            expectedStatus = 200, maximumResponseBytes = 192 * 1024)
    } catch (failure: ApiFailure) {
        if (failure.status == 404) return null
        throw failure
    }
    return verifiedXmppAcceptance(receipt, to, origin, expected)
}

internal fun verifiedXmppAcceptance(receipt: JSONObject, to: String, origin: String, expected: XmppEncrypted): XmppAccepted {
    require(receipt.strictString("origin_id") == origin && receipt.strictString("to") == to)
    val received = decodeXmppEncrypted(receipt.getJSONObject("content"))
    require(received == expected)
    val id = receipt.strictString("archive_id").also { require(isXmppArchiveId(it)) }
    val recordedAt = if (receipt.has("recorded_at_ms")) historyUnsigned(receipt.strictString("recorded_at_ms"))
        .also { require(it <= Long.MAX_VALUE.toULong()) }.toLong() else null
    return XmppAccepted(id, recordedAt)
}

internal fun decodeXmppEncrypted(content: JSONObject, room: Boolean = false): XmppEncrypted {
    val keyList = content.getJSONArray("keys")
    val maximum = if (room) XmppMaximumRoomDevices else 2 * XmppMaximumDevices
    require(keyList.length() in 1..maximum)
    return XmppEncrypted(content.xmppDevice("sender_device"), content.strictString("initialization_vector"),
        List(keyList.length()) { index ->
            val key = keyList.getJSONObject(index)
            XmppKey(key.xmppDevice("device"), key.get("prekey") as Boolean, key.strictString("ciphertext"))
        }, if (content.get("ciphertext") == JSONObject.NULL) null else content.strictString("ciphertext"))
        .also { require(!room || it.isRoomEnvelope()) }
}

private fun JSONObject.xmppDevice(field: String): UInt =
    requireNotNull((get(field) as? Number)?.toString()?.toUIntOrNull()).also { require(it > 0u) }
