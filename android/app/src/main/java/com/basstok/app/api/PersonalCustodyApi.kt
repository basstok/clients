package com.basstok.app.api

import com.basstok.app.model.*
import org.json.JSONObject

private const val ClaimPath = "/api/v1/private-chat-histories"
private const val ArchivePath = "/api/v1/authored-contributions"
private const val MaximumArchiveResponseBytes = 8 * 1024 * 1024
private const val CopyResponseTimeoutMillis = 31 * 60 * 1000

internal suspend fun BasstokApi.custodyContextAccount(): String {
    val context = sessionAuthenticationContext(request("/api/v1/context", maximumResponseBytes = 8192))
    if (BasstokEndpoint.normalizeBaseUrl(context.origin, allowLocalHttp = false) != baseUrl) throw CustodyOriginChanged()
    return context.accountId
}

internal class CustodyOriginChanged : Exception()

internal suspend fun BasstokApi.importedConversations(after: String?): ImportedConversations {
    require(after == null || privateSourceIdentity.matches(after))
    val response = request("$ClaimPath/available", mapOf("after" to after), auth = true,
        maximumResponseBytes = 128 * 1024)
    val importId = response.strictString("import_id")
    val digest = response.strictString("source_sha256")
    val items = response.getJSONArray("items")
    require(privateSourceIdentity.matches(importId) && communicationDigest.matches(digest) && items.length() <= 32)
    val next = response.optionalStrictString("next_after")
    require(next == null || (privateSourceIdentity.matches(next) && next != after))
    val conversations = List(items.length()) { index ->
        val row = items.getJSONObject(index)
        val count = row.positiveSequence("message_count")
        require(count <= Long.MAX_VALUE.toULong())
        CustodySource.Conversation(importId, digest, row.strictString("conversation_id"),
            row.optionalStrictString("title"), count.toLong())
    }
    require(conversations.distinctBy(CustodySource.Conversation::id).size == conversations.size)
    return ImportedConversations(importId, digest, conversations, next)
}

internal suspend fun BasstokApi.contributionArchives(after: String? = null): ContributionArchives {
    val response = request(ArchivePath, mapOf("after" to after), auth = true, maximumResponseBytes = 16 * 1024)
    val items = response.getJSONArray("items")
    require(items.length() <= 64)
    val ids = List(items.length()) { index ->
        (items.get(index) as String).also { require(communicationDigest.matches(it)) }
    }
    return ContributionArchives(ids, boundedContinuation(response.optionalStrictString("next_after"), after))
}

// The one-use code exists only between explicit confirmation and redemption.
internal class CustodyGrant(val resultId: String, private val code: String) {
    fun redemption() = JSONObject().put("code", code)
}

internal suspend fun BasstokApi.authorizeCustody(source: CustodySource, destination: MemberIdentity): CustodyGrant {
    val history = source is CustodySource.Conversation
    val suffix = if (history) "authorize-claim" else "authorize-authored-copy"
    val response = request("$ClaimPath/$suffix", method = "POST", auth = true,
        body = JSONObject().put("personal_account_id", destination.accountId)
            .put("personal_member_id", destination.memberId).put("source", source.selection()),
        maximumResponseBytes = 8192)
    val code = response.strictString("code")
    val id = response.strictString("result_id")
    require(communicationDigest.matches(code))
    if (source is CustodySource.Contribution) {
        require(communicationDigest.matches(id))
        if (response.strictString("body_sha256") != source.bodyDigest ||
            response.optionalStrictString("title") != source.title.takeIf { source.replyId == null })
            throw CustodyRevisionChanged()
    } else require(validCustodyChatId(id))
    return CustodyGrant(id, code)
}

internal class CustodyRevisionChanged : Exception()

internal suspend fun BasstokApi.redeemConversation(grant: CustodyGrant, owner: MemberIdentity): String {
    val value = request("$ClaimPath/claim", method = "POST", body = grant.redemption(), auth = true,
        maximumResponseBytes = 64 * 1024, responseTimeoutMillis = CopyResponseTimeoutMillis)
    val form = value.getJSONObject("form")
    require(value.strictString("id") == grant.resultId && value.strictString("owner_account_id") == owner.accountId &&
        form.strictString("type") == "imported_history" && memberIdentity(form.getJSONObject("owner")) == owner &&
        form.getJSONObject("state").strictString("type") == "published")
    return grant.resultId
}

internal suspend fun BasstokApi.redeemContribution(grant: CustodyGrant, owner: MemberIdentity): SavedContribution =
    savedContribution(request("$ClaimPath/copy-authored", method = "POST", body = grant.redemption(), auth = true,
        maximumResponseBytes = MaximumArchiveResponseBytes, responseTimeoutMillis = CopyResponseTimeoutMillis),
        grant.resultId, owner)

internal suspend fun BasstokApi.readSavedContribution(id: String, owner: MemberIdentity): SavedContribution {
    require(communicationDigest.matches(id))
    return savedContribution(request("$ArchivePath/$id", auth = true, maximumResponseBytes = MaximumArchiveResponseBytes), id, owner)
}

private fun savedContribution(value: JSONObject, id: String, owner: MemberIdentity): SavedContribution {
    require(value.strictString("id") == id && memberIdentity(value.getJSONObject("owner")) == owner)
    val authority = memberIdentity(value.getJSONObject("authority"))
    require(authority.accountId != owner.accountId)
    val source = value.getJSONObject("source")
    val story = source.strictString("story_id")
    val reply = source.optionalStrictString("reply_id")
    require(story != "index" && validContributionIdentity(story) && (reply == null || validContributionIdentity(reply)))
    val rows = value.getJSONArray("attachments")
    val files = List(rows.length()) { index ->
        val file = rows.getJSONObject(index)
        val size = (file.get("size") as Number).toString().toLong()
        val attachment = Asset(file.strictString("id"), file.strictString("name"), file.strictString("media_type"),
            size, file.strictString("sha256"))
        require(validCustodyChatId(attachment.id) && size in 0..68_719_476_736L && communicationDigest.matches(attachment.sha256))
        attachment
    }
    require(files.distinctBy(Asset::id).size == files.size)
    return SavedContribution(id, authority, owner, story, reply, value.optionalStrictString("title"),
        value.strictString("body"), value.optionalStrictString("cover_line"), files)
}

internal fun contributionAttachmentPath(archive: SavedContribution, attachment: Asset): String {
    require(attachment in archive.attachments)
    return "$ArchivePath/${archive.id}/attachments/${attachment.id}"
}

internal suspend fun BasstokApi.importedMessageAttachment(chatId: String, messageId: String, id: String): Asset {
    require(validCustodyChatId(id) && validCommunicationReference(chatId) && validCommunicationReference(messageId))
    val attachment = asset(request(importedMessageAttachmentPath(id),
        importedMessageAttachmentQuery(chatId, messageId) + ("metadata" to 1), auth = true,
        maximumResponseBytes = 8192))
    require(attachment.id == id)
    return attachment
}

internal fun importedMessageAttachmentPath(id: String) =
    "/api/v1/assets/${BasstokEndpoint.pathSegment(id)}"

internal fun importedMessageAttachmentQuery(chatId: String, messageId: String) =
    mapOf("chat_id" to chatId, "message_id" to messageId)
