package com.basstok.app.api

import com.basstok.app.model.MemberIdentity
import com.basstok.app.model.boundedContinuation
import com.basstok.app.model.memberIdentity
import com.basstok.app.model.optionalStrictString
import com.basstok.app.model.strictString
import com.basstok.app.secure.XmppEncrypted
import com.basstok.app.secure.historyUnsigned
import com.basstok.app.secure.isXmppArchiveId
import java.net.URI
import org.json.JSONArray
import org.json.JSONObject


private const val RoomsPath = "$XmppAccountPath/rooms"
internal const val MaximumXmppRoomMembers = 32
private const val RoomsPageSize = 16
private val roomAccount = Regex("[a-z0-9-]{1,128}")
private val roomUuid = Regex("[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}")
private val standardRoomName = Regex("[a-z0-9][a-z0-9-]{3,62}[a-z0-9]")

internal data class XmppRoomLocator(val accountId: String, val id: String) {
    init { require(roomAccount.matches(accountId) && roomUuid.matches(id)) }
    val apiPath get() = "$RoomsPath/$accountId/$id"
    val joinPath get() = "/xmpp/rooms/$accountId/$id"
    fun jid(host: String) = "room-$accountId.$id@$host"
    fun admitsJid(value: String, host: String): Boolean = value == jid(host) ||
        (value.substringAfter('@', "") == host && standardRoomName.matches(value.substringBefore('@')) &&
            !validHostedXmppJid(value))
}

internal data class XmppRoomMember(val member: MemberIdentity, val jid: String)
internal data class XmppRoomInvitation(val member: MemberIdentity, val id: String, val joinUrl: String)

internal data class XmppRoom(
    val locator: XmppRoomLocator,
    val title: String,
    val founder: MemberIdentity,
    val revision: ULong,
    val members: List<XmppRoomMember>,
    val jid: String?,
    val invitation: String?,
    val pending: List<XmppRoomInvitation>,
    val joinUrl: String,
) {
    val joined get() = invitation == null
}

internal data class XmppRoomPage(val items: List<XmppRoom>, val cursor: String?)
internal data class XmppRoomAccepted(val id: String, val recordedAtMillis: Long)

internal fun validXmppRoomTitle(title: String) =
    title.isNotBlank() && title.toByteArray().size <= 256 && title.none { it < ' ' || it == '\u007f' }

private fun validRoomJoinUrl(value: String, locator: XmppRoomLocator): Boolean =
    value.length <= 2048 && runCatching {
        val link = URI(value)
        val host = link.host ?: return@runCatching false
        link.scheme == "https" && xmppDnsName(host) && link.rawUserInfo == null &&
            link.port in -1..65535 && link.port != 0 &&
            link.rawPath == locator.joinPath && link.rawQuery == null && link.rawFragment == null
    }.getOrDefault(false)

private fun JSONArray.roomObjects(maximum: Int): List<JSONObject> {
    require(length() <= maximum)
    return List(length()) { getJSONObject(it) }
}

internal fun decodeXmppRoom(
    reply: JSONObject, owner: MemberIdentity, endpoint: XmppAccountEndpoint, expected: XmppRoomLocator? = null,
): XmppRoom {
    require(endpoint.encryptedRooms)
    val locator = XmppRoomLocator(reply.strictString("room_account_id"), reply.strictString("id"))
    val title = reply.strictString("title")
    val founder = memberIdentity(reply.getJSONObject("founder"))
    val revision = historyUnsigned(reply.strictString("membership_revision"))
    val joined = !(reply.get("invited") as Boolean)
    val invitation = reply.optionalStrictString("invitation_id")
    val jid = reply.optionalStrictString("jid")
    val members = reply.getJSONArray("members").roomObjects(MaximumXmppRoomMembers).map(::memberIdentity)
    val bindings = if (reply.has("member_jids"))
        reply.getJSONArray("member_jids").roomObjects(MaximumXmppRoomMembers).map { row ->
            XmppRoomMember(memberIdentity(row.getJSONObject("member")), row.strictString("jid"))
        }
    else emptyList()
    val pending = if (reply.has("invitations"))
        reply.getJSONArray("invitations").roomObjects(MaximumXmppRoomMembers).map { row ->
            val member = memberIdentity(row.getJSONObject("member"))
            val id = row.strictString("invitation_id")
            val url = row.strictString("join_url")
            require(roomUuid.matches(id) && validRoomJoinUrl(url, locator) && member !in members)
            XmppRoomInvitation(member, id, url)
        }
    else emptyList()
    val joinUrl = reply.strictString("join_url")
    require((expected == null || locator == expected) && founder.accountId == locator.accountId &&
        validXmppRoomTitle(title) && validRoomJoinUrl(joinUrl, locator) && members.toSet().size == members.size &&
        pending.size + members.size <= MaximumXmppRoomMembers &&
        pending.distinctBy(XmppRoomInvitation::member).size == pending.size &&
        pending.distinctBy(XmppRoomInvitation::id).size == pending.size && (pending.isEmpty() || owner == founder))
    if (joined) {
        require(invitation == null && revision != 0uL && jid != null && locator.admitsJid(jid, endpoint.host) &&
            founder in members && owner in members && bindings.map(XmppRoomMember::member).toSet() == members.toSet() &&
            bindings.size == members.size && bindings.distinctBy(XmppRoomMember::jid).size == bindings.size &&
            bindings.all { validHostedXmppJid(it.jid) && it.jid.substringAfter('@') == endpoint.host } &&
            bindings.single { it.member == owner }.jid == endpoint.jid)
    } else {
        require(owner != founder && invitation != null && roomUuid.matches(invitation) && revision == 0uL &&
            jid == null && members.isEmpty() && bindings.isEmpty() && pending.isEmpty())
    }
    return XmppRoom(locator, title, founder, revision, bindings, jid, invitation, pending, joinUrl)
}

internal fun decodeXmppRooms(data: JSONObject, owner: MemberIdentity, endpoint: XmppAccountEndpoint,
                             cursor: String?): XmppRoomPage {
    val rows = data.getJSONArray("items").roomObjects(RoomsPageSize).map { decodeXmppRoom(it, owner, endpoint) }
    require(rows.distinctBy(XmppRoom::locator).size == rows.size)
    val next = boundedContinuation(data.optionalStrictString("next_cursor"), cursor)
    require(next == null || next.toByteArray().size <= 4096)
    return XmppRoomPage(rows, next)
}

internal suspend fun BasstokApi.xmppRooms(
    owner: MemberIdentity, endpoint: XmppAccountEndpoint, cursor: String? = null,
): XmppRoomPage {
    require(endpoint.encryptedRooms && (cursor == null || cursor.toByteArray().size in 1..4096))
    val data = request(RoomsPath, auth = true, query = mapOf("cursor" to cursor), expectedStatus = 200,
        maximumResponseBytes = 1024 * 1024)
    return decodeXmppRooms(data, owner, endpoint, cursor)
}

internal suspend fun BasstokApi.xmppRoom(
    owner: MemberIdentity, endpoint: XmppAccountEndpoint, locator: XmppRoomLocator,
): XmppRoom {
    require(endpoint.encryptedRooms)
    val data = request(locator.apiPath, auth = true, expectedStatus = 200, maximumResponseBytes = 64 * 1024)
    return decodeXmppRoom(data, owner, endpoint, locator)
}

internal suspend fun BasstokApi.changeXmppRoomMember(
    owner: MemberIdentity, endpoint: XmppAccountEndpoint, room: XmppRoom,
    member: MemberIdentity, remove: Boolean,
): XmppRoom {
    require(endpoint.encryptedRooms && room.founder == owner && room.joined && member != owner)
    val command = if (remove) "remove" else "invite"
    val data = request("${room.locator.apiPath}/$command", auth = true, method = "POST",
        body = JSONObject().put("member", member.json()), expectedStatus = 200, maximumBodyBytes = 2048,
        maximumResponseBytes = 64 * 1024)
    val updated = decodeXmppRoom(data, owner, endpoint, room.locator)
    val listed = updated.members.any { it.member == member } || updated.pending.any { it.member == member }
    require(updated.founder == owner && listed != remove && updated.revision >= room.revision)
    return updated
}

internal suspend fun BasstokApi.acceptXmppRoom(
    owner: MemberIdentity, endpoint: XmppAccountEndpoint, room: XmppRoom,
): XmppRoom {
    check(endpoint.encryptedRooms)
    val id = checkNotNull(room.invitation)
    val data = request("${room.locator.apiPath}/accept", auth = true, method = "POST",
        body = JSONObject().put("invitation_id", id), expectedStatus = 200, maximumBodyBytes = 2048,
        maximumResponseBytes = 64 * 1024)
    return decodeXmppRoom(data, owner, endpoint, room.locator).also { require(it.joined && it.founder == room.founder) }
}

internal suspend fun BasstokApi.xmppRoomAccepted(
    endpoint: XmppAccountEndpoint, locator: XmppRoomLocator, origin: String, revision: ULong, devicesSha256: String,
    expected: XmppEncrypted,
): XmppRoomAccepted? {
    require(endpoint.encryptedRooms && roomUuid.matches(origin) && revision > 0uL &&
        isXmppArchiveId(devicesSha256) && expected.isRoomEnvelope())
    val data = try {
        request("${locator.apiPath}/sent", auth = true, query = mapOf("origin_id" to origin),
            expectedStatus = 200, maximumResponseBytes = 192 * 1024)
    } catch (failure: ApiFailure) {
        if (failure.status == 404 && failure.code == "xmpp_room_origin_absent") return null
        throw failure
    }
    require(data.strictString("origin_id") == origin && historyUnsigned(data.strictString("membership_revision")) == revision &&
        data.strictString("devices_sha256") == devicesSha256 &&
        decodeXmppEncrypted(data.getJSONObject("content"), room = true) == expected)
    val id = data.strictString("archive_id").also { require(isXmppArchiveId(it)) }
    val timestamp = historyUnsigned(data.strictString("recorded_at_ms"))
    require(timestamp in 1uL..253402300799999uL)
    return XmppRoomAccepted(id, timestamp.toLong())
}
