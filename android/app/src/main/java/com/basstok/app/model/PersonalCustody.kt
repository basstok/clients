package com.basstok.app.model

import java.security.MessageDigest
import java.util.UUID
import org.json.JSONObject


internal val privateSourceIdentity = Regex("[A-Za-z0-9_-]{1,128}")

internal sealed interface CustodySource {
    val title: String?
    fun selection(): JSONObject

    data class Conversation(
        val importId: String, val sourceDigest: String, val id: String,
        override val title: String?, val messageCount: Long,
    ) : CustodySource {
        init {
            require(privateSourceIdentity.matches(importId) && communicationDigest.matches(sourceDigest) &&
                privateSourceIdentity.matches(id) && messageCount > 0)
        }

        override fun selection() = JSONObject().put("import_id", importId)
            .put("source_sha256", sourceDigest).put("conversation_id", id)
    }

    data class Contribution(
        val storyId: String, val replyId: String?, override val title: String,
        val excerpt: String, val bodyDigest: String,
    ) : CustodySource {
        init {
            require(storyId != "index" && validContributionIdentity(storyId) &&
                (replyId == null || validContributionIdentity(replyId)) && communicationDigest.matches(bodyDigest))
        }

        override fun selection() = JSONObject().put("story_id", storyId).apply {
            replyId?.let { put("reply_id", it) }
        }
    }
}

internal fun validContributionIdentity(value: String): Boolean =
    value.toByteArray().size in 1..256 && value.none(Char::isISOControl)

internal fun custodyBodyDigest(body: String): String =
    MessageDigest.getInstance("SHA-256").digest(body.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }

internal fun contributionExcerpt(body: String): String {
    val end = body.offsetByCodePoints(0, minOf(240, body.codePointCount(0, body.length)))
    return body.substring(0, end) + if (end < body.length) "…" else ""
}

internal fun validCustodyChatId(id: String): Boolean =
    runCatching { UUID.fromString(id).toString() == id }.getOrDefault(false)

internal data class ImportedConversations(
    val importId: String, val sourceDigest: String,
    val items: List<CustodySource.Conversation>, val next: String?,
)

internal data class ContributionArchives(val items: List<String>, val next: String?)

internal data class SavedContribution(
    val id: String, val authority: MemberIdentity, val owner: MemberIdentity,
    val storyId: String, val replyId: String?, val title: String?, val body: String,
    val coverLine: String?, val attachments: List<Asset>,
)
