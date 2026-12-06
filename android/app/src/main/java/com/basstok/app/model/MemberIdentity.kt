package com.basstok.app.model

import org.json.JSONObject

data class MemberIdentity(val accountId: String, val memberId: String) {
    init {
        require(accountId.isNotBlank() && accountId.toByteArray().size <= 256 && accountId.none(Char::isISOControl))
        require(memberId.isNotBlank() && memberId.toByteArray().size <= 128 && memberId.none(Char::isISOControl))
    }

    internal fun json(): JSONObject = JSONObject().put("account_id", accountId).put("member_id", memberId)
}

internal fun memberIdentity(json: JSONObject) =
    MemberIdentity(json.strictString("account_id"), json.strictString("member_id"))

internal fun JSONObject.positiveSequence(field: String): ULong =
    requireNotNull((get(field) as? Number)?.toString()?.toULongOrNull()).also { require(it > 0uL) }

internal fun JSONObject.optionalSequence(field: String): ULong? =
    if (has(field) && !isNull(field)) positiveSequence(field) else null

internal fun JSONObject.sequenceField(field: String, value: ULong): JSONObject =
    put(field, java.math.BigInteger(value.toString()))

internal val communicationDigest = Regex("[0-9a-f]{64}")
internal val communicationReference = Regex("[A-Za-z0-9_.-]{1,128}")
internal fun validCommunicationReference(id: String) = id != "index" && communicationReference.matches(id)

internal fun boundedContinuation(cursor: String?, previous: String?): String? = cursor?.also {
    require(it.length in 1..4096 && it != previous)
}
