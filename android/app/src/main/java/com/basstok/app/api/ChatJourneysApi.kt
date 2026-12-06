package com.basstok.app.api

import com.basstok.app.model.*
import org.json.JSONObject
import java.util.UUID

private fun DirectRecipientInput.wire(): Pair<String, String> = when (this) {
    is DirectRecipientInput.Phone -> "phone_number" to value
    is DirectRecipientInput.Address -> "address" to value
}

internal suspend fun BasstokApi.findDirectRecipient(owner: MemberIdentity, input: DirectRecipientInput): DirectRecipientMatch =
    directRecipientMatch(request("/api/v1/direct-chats", auth = true, query = mapOf(input.wire())), owner, input)

internal suspend fun BasstokApi.createPersonalDirectChat(owner: MemberIdentity, match: DirectRecipientMatch): Chat =
    qualifiedChat(request("/api/v1/direct-chats", method = "POST", auth = true,
        body = JSONObject().put(match.input.wire().first, match.input.value)
            .put("expected_recipient", match.member.json()), expectedStatus = 200)).also {
        if (!exactPersonalDirectChat(it, owner, match.member))
            throw ApiFailure(403, "direct_recipient_changed", false, "This recipient is unavailable.")
    }

internal suspend fun BasstokApi.filedChats(owner: MemberIdentity, folder: ChatFolder, query: String, cursor: String? = null): FiledChats {
    require(query.toByteArray().size <= 256)
    return filedChats(request("/api/v1/member-access/messages", auth = true,
        query = mapOf("folder" to folder.wire, "section" to "messages", "limit" to 50,
            "query" to query.ifEmpty { null }, "cursor" to cursor)), owner, folder, cursor)
}

internal suspend fun BasstokApi.moveFiledChat(owner: MemberIdentity, row: FiledChat, folder: ChatFolder) {
    require(owner in row.chat.participantIdentities && row.folder != folder)
    val target = row.target()
    val mutation = JSONObject().put("owner", owner.json()).put("target", target)
        .put("folder", folder.wire).sequenceField("expected_revision", row.revision)
    val response = request("/api/v1/member-access/messages/filing", method = "PUT", auth = true, body = mutation,
        idempotencyKey = UUID.randomUUID().toString())
    val returned = response.getJSONObject("target")
    val chat = returned.getJSONObject("chat")
    require(returned.strictString("type") == "chat" && chat.strictString("chat_id") == row.chat.id &&
        chat.strictString("owner_account_id") == row.accountId && response.strictString("folder") == folder.wire &&
        response.unsignedInteger("revision") > row.revision)
}

private val PrivatePhoneHistory.path: String get() = when (this) {
    PrivatePhoneHistory.Texts -> "/api/v1/phone-texts"
    PrivatePhoneHistory.Faxes -> "/api/v1/phone-faxes"
}

internal suspend fun BasstokApi.privatePhoneHistory(
    owner: MemberIdentity, kind: PrivatePhoneHistory, before: ULong? = null,
): PrivatePhoneReceipts {
    val json = request(kind.path, auth = true, query = mapOf("limit" to 30, "before_sequence" to before?.toString()))
    val list = json.getJSONArray("items")
    require(list.length() <= 30)
    val items = List(list.length()) { privatePhoneReceipt(list.getJSONObject(it), owner, kind) }
    require(items.distinctBy(PrivatePhoneReceipt::id).size == items.size)
    val next = json.optionalSequence("next_before")
    require(next == null || before == null || next < before)
    return PrivatePhoneReceipts(items, next)
}

internal suspend fun BasstokApi.exactPrivatePhoneReceipt(owner: MemberIdentity, kind: PrivatePhoneHistory, id: String): PrivatePhoneReceipt {
    require(UUID.fromString(id).toString() == id)
    return privatePhoneReceipt(request("${kind.path}/${BasstokEndpoint.pathSegment(id)}", auth = true), owner, kind)
        .also { require(it.id == id) }
}

internal data class PrivatePhoneSender(val address: String)

internal suspend fun BasstokApi.privatePhoneSender(kind: PrivatePhoneHistory): PrivatePhoneSender? =
    when (kind) {
        PrivatePhoneHistory.Texts -> request("/api/v1/account/sms", auth = true).let {
            if (it.requiredBoolean("can_send")) PrivatePhoneSender(it.strictString("sender")) else null
        }
        PrivatePhoneHistory.Faxes -> request("/api/v1/phone-faxes/sending", auth = true).let {
            val senders = it.getJSONArray("sender_numbers")
            if (it.requiredBoolean("available") && senders.length() == 1) PrivatePhoneSender(senders.getString(0)) else null
        }
    }

internal suspend fun BasstokApi.sendOwnedText(owner: MemberIdentity, attempt: UUID, recipient: String, text: String): PrivatePhoneReceipt {
    require(validPhoneNumber(recipient) && text.isNotBlank() && text.codePointCount(0, text.length) <= 1600 &&
        text.toByteArray().size <= 6400)
    val json = request(PrivatePhoneHistory.Texts.path, method = "POST", auth = true,
        idempotencyKey = attempt.toString(), body = JSONObject().put("recipient", recipient).put("text", text))
    require(json.getJSONObject("sms").strictString("to") == recipient &&
        json.getJSONObject("sms").strictString("direction") == "outgoing")
    return privatePhoneReceipt(json, owner, PrivatePhoneHistory.Texts)
}

internal suspend fun BasstokApi.sendOwnedFax(owner: MemberIdentity, attempt: UUID, input: FaxSendInput): PrivatePhoneReceipt {
    val json = request(PrivatePhoneHistory.Faxes.path, method = "POST", auth = true,
        idempotencyKey = attempt.toString(), body = input.json(), maximumBodyBytes = FaxSendInput.maximumBodyBytes)
    val fax = messageFax(json.getJSONObject("fax"))
    require(fax.to == input.recipient && fax.direction == "outgoing" && fax.pages == input.pages.size)
    return privatePhoneReceipt(json, owner, PrivatePhoneHistory.Faxes)
}

// The bearer still belongs to
// the routed Account; owner_account_id selects only the exact Chat storage.
internal suspend fun BasstokApi.sendQualifiedMessage(
    target: ChatLocator, author: MemberIdentity, attempt: String, body: String, assetIds: List<String>,
): Message {
    require(target.ownerAccountId == author.accountId || assetIds.isEmpty())
    val message = wireMessage(request(
        "/api/v1/chats/${BasstokEndpoint.pathSegment(target.chatId)}/messages",
        query = mapOf("owner_account_id" to target.ownerAccountId), method = "POST",
        auth = true, idempotencyKey = attempt,
        body = JSONObject().put("body", body).put("asset_ids", org.json.JSONArray(assetIds)),
    ))
    require(message.memberId == author.memberId && message.authorAccountId == author.accountId &&
        message.assetIds == assetIds)
    return message
}
