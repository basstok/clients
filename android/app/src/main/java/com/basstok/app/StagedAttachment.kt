package com.basstok.app

import org.json.JSONArray
import org.json.JSONObject

internal const val MaximumStagedAttachments = 24
internal const val MaximumActiveAttachmentScopes = 8
private const val MaximumStagedAttachmentOwners = MaximumStagedAttachments + 8
private const val MaximumStagedAttachmentBytes = 128 * 1024

internal enum class StagedAttachmentKind {
    Content,
    Chat,
    ContentCreate,
}

internal data class StagedAttachmentScope(
    val communityOrigin: String,
    val accountId: String,
    val memberId: String,
    val sessionGeneration: Long,
    val kind: StagedAttachmentKind,
    val resourceId: String,
    val instanceId: String,
)

internal data class StagedAttachment(
    val id: String,
    val scope: StagedAttachmentScope,
    val uri: String,
)

internal fun encodeStagedAttachments(values: Collection<StagedAttachment>): String {
    require(values.size <= MaximumStagedAttachmentOwners)
    require(values.map(StagedAttachment::id).distinct().size == values.size)
    require(values.all(::validStagedAttachment))
    val encoded = JSONArray(values.map { value ->
        JSONObject()
            .put("id", value.id)
            .put("community_origin", value.scope.communityOrigin)
            .put("account_id", value.scope.accountId)
            .put("member_id", value.scope.memberId)
            .put("session_generation", value.scope.sessionGeneration)
            .put("kind", value.scope.kind.name)
            .put("resource_id", value.scope.resourceId)
            .put("instance_id", value.scope.instanceId)
            .put("uri", value.uri)
    }).toString()
    require(encoded.toByteArray(Charsets.UTF_8).size <= MaximumStagedAttachmentBytes)
    return encoded
}

private fun validStagedAttachment(value: StagedAttachment): Boolean =
    value.id.isNotBlank() && value.id.length <= 128 &&
        value.scope.communityOrigin.isNotBlank() &&
        value.scope.communityOrigin.length <= 2_048 &&
        validAccountIdentity(value.scope.accountId) &&
        com.basstok.app.api.validMemberIdentity(value.scope.memberId) &&
        value.scope.sessionGeneration >= 0 &&
        value.scope.resourceId.isNotBlank() &&
        value.scope.resourceId.length <= 256 &&
        value.scope.instanceId.isNotBlank() &&
        value.scope.instanceId.length <= 128 &&
        value.uri.isNotBlank() && value.uri.length <= 8_192

internal fun decodeStagedAttachmentsOrNull(encoded: String): List<StagedAttachment>? = runCatching {
    require(encoded.toByteArray(Charsets.UTF_8).size <= MaximumStagedAttachmentBytes)
    val values = JSONArray(encoded)
    require(values.length() <= MaximumStagedAttachmentOwners)
    buildList(values.length()) {
        repeat(values.length()) { index ->
            val value = values.getJSONObject(index)
            val staged = StagedAttachment(
                id = value.getString("id"),
                scope = StagedAttachmentScope(
                    communityOrigin = value.getString("community_origin"),
                    accountId = value.getString("account_id"),
                    memberId = value.getString("member_id"),
                    sessionGeneration = value.getLong("session_generation"),
                    kind = StagedAttachmentKind.valueOf(value.getString("kind")),
                    resourceId = value.getString("resource_id"),
                    instanceId = value.getString("instance_id"),
                ),
                uri = value.getString("uri"),
            )
            require(validStagedAttachment(staged))
            add(staged)
        }
    }.also { values ->
        require(values.map(StagedAttachment::id).distinct().size == values.size)
    }
}.getOrNull()

internal fun decodeStagedAttachments(encoded: String): List<StagedAttachment> =
    decodeStagedAttachmentsOrNull(encoded).orEmpty()

internal fun StagedAttachmentScope.accepts(
    communityOrigin: String,
    accountId: String?,
    memberId: String?,
    sessionGeneration: Long,
    kind: StagedAttachmentKind,
    resourceId: String,
): Boolean = this.communityOrigin == communityOrigin &&
    this.accountId == accountId && this.memberId == memberId &&
    this.sessionGeneration == sessionGeneration && this.kind == kind &&
    this.resourceId == resourceId
