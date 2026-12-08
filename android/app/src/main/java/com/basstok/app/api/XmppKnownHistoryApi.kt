package com.basstok.app.api

import com.basstok.app.httpsAuthenticationOrigin
import com.basstok.app.model.strictString
import com.basstok.app.secure.XmppHistoryPosition
import com.basstok.app.secure.XmppHistorySealedLimit
import com.basstok.app.secure.XmppLocalLogin
import com.basstok.app.secure.historyUnsigned
import com.basstok.app.secure.isHistoryToken
import com.basstok.app.secure.isXmppArchiveId
import com.basstok.app.secure.knownHistoryBase64
import com.basstok.app.secure.knownHistoryDigest
import com.basstok.app.secure.knownHistorySealed
import org.json.JSONObject

private const val Path = "$XmppAccountPath/recovery"
private const val MetadataLimit = 4096
private const val CursorLimit = 204
internal const val XmppHistoryRequestLimit = 4 * ((XmppHistorySealedLimit + 2) / 3) + 1024
private const val SegmentLimit = 4 * ((XmppHistorySealedLimit + 2) / 3) + MetadataLimit

internal data class XmppHistorySelection(
    val revision: ULong,
    val epoch: String?,
    val keyId: String?,
    val head: String?,
    val ordinal: ULong?,
    val cursor: String?,
    val pendingRequestId: String? = null,
    val retirementPending: Boolean = false,
) {
    init {
        require(pendingRequestId == null || isHistoryToken(pendingRequestId))
        if (head == null) {
            require(epoch == null && keyId == null && ordinal == null && cursor == null)
        } else {
            require(revision > 0uL && isHistoryToken(epoch) && isHistoryToken(keyId) && isXmppArchiveId(head) &&
                ordinal != null && ordinal > 0uL && validHistoryCursor(cursor))
        }
    }
}

internal class XmppHistorySegment(
    val position: XmppHistoryPosition,
    val id: String,
    val sealed: ByteArray,
    val digest: String,
    val nextCursor: String?,
)

internal suspend fun BasstokApi.xmppHistorySelection(): XmppHistorySelection {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    return decodeXmppHistorySelection(request(Path, auth = true, expectedStatus = 200,
        maximumResponseBytes = MetadataLimit))
}

internal fun decodeXmppHistorySelection(value: JSONObject): XmppHistorySelection =
    XmppHistorySelection(
        historyUnsigned(value.strictString("revision")), value.historyOptional("epoch"),
        value.historyOptional("key_id"), value.historyOptional("head"),
        value.historyOptional("ordinal")?.let(::historyUnsigned), value.historyOptional("cursor"),
        value.historyOptional("pending_request_id"), value.historyFlag("retirement_pending"),
    )

internal suspend fun BasstokApi.xmppHistorySegment(cursor: String): XmppHistorySegment {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    require(validHistoryCursor(cursor))
    val value = request(Path, query = mapOf("cursor" to cursor), auth = true, expectedStatus = 200,
        maximumResponseBytes = SegmentLimit)
    return decodeXmppHistorySegment(value)
}

internal fun decodeXmppHistorySegment(value: JSONObject): XmppHistorySegment {
    val position = XmppHistoryPosition(value.strictString("epoch"), value.strictString("key_id"),
        historyUnsigned(value.strictString("ordinal")), value.historyOptional("previous"),
        value.strictString("request_id"))
    val id = value.strictString("id")
    val digest = value.strictString("ciphertext_sha256")
    val next = value.historyOptional("next_cursor")
    require(isXmppArchiveId(id) && id != position.previous &&
        (if (position.previous == null) next == null else validHistoryCursor(next)))
    val sealed = knownHistorySealed(value.strictString("sealed"))
    require(knownHistoryDigest(sealed) == digest)
    return XmppHistorySegment(position, id, sealed, digest, next)
}

internal suspend fun BasstokApi.appendXmppHistory(revision: ULong, position: XmppHistoryPosition,
                                                 sealed: ByteArray, login: XmppLocalLogin): XmppHistorySelection {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    val body = xmppHistoryAppendBody(revision, position, sealed, login)
    return decodeXmppHistorySelection(request(Path, method = "POST", body = body, auth = true,
        expectedStatus = 200, maximumBodyBytes = XmppHistoryRequestLimit, maximumResponseBytes = MetadataLimit))
}

internal fun xmppHistoryAppendBody(revision: ULong, position: XmppHistoryPosition, sealed: ByteArray,
                                  login: XmppLocalLogin): JSONObject {
    require(sealed.size in 29..XmppHistorySealedLimit)
    // All strings here are validated decimal, lowercase hex or canonical Base64. Android
    // JSONStringer escapes every solidus even though JSON permits the compact form.
    return object : JSONObject() {
        override fun toString(): String = super.toString().replace("\\/", "/")
    }.apply {
        put("revision", revision.toString())
        put("epoch", position.epoch)
        put("key_id", position.keyId)
        put("request_id", position.requestId)
        put("sealed", knownHistoryBase64(sealed))
        put("installation", login.historyCredential())
        position.previous?.let { put("previous", it) }
    }
}

private fun XmppLocalLogin.historyCredential(): JSONObject {
    require(isXmppArchiveId(id) && password.size == 64 && password.all { it in 'a'..'f' || it in '0'..'9' })
    return JSONObject().put("id", id).put("password", String(password))
}

internal enum class XmppHistoryLifecycle(val path: String) {
    Discard("discard"), Clear("clear"), Retire("retire"),
}

internal suspend fun BasstokApi.maintainXmppHistory(operation: XmppHistoryLifecycle, revision: ULong,
    requestId: String?, login: XmppLocalLogin): XmppHistorySelection {
    check(httpsAuthenticationOrigin(baseUrl) != null)
    require(if (operation == XmppHistoryLifecycle.Retire) requestId == null else isHistoryToken(requestId))
    val body = JSONObject().put("revision", revision.toString()).put("installation", login.historyCredential())
    requestId?.let { body.put("request_id", it) }
    val result = request("$Path/${operation.path}", auth = true, method = "POST", body = body,
        expectedStatus = 200, maximumBodyBytes = 1024, maximumResponseBytes = MetadataLimit)
    val selection = decodeXmppHistorySelection(result.getJSONObject("selection"))
    require(selection.retirementPending == (result.get("retirement_pending") as Boolean) &&
        selection.pendingRequestId == result.historyOptional("pending_request_id"))
    return selection
}

private fun JSONObject.historyOptional(name: String): String? = if (has(name)) strictString(name) else null

private fun JSONObject.historyFlag(name: String): Boolean = if (has(name)) get(name) as Boolean else false

internal fun validHistoryCursor(cursor: String?): Boolean =
    cursor != null && cursor.length in 1..CursorLimit && cursor.all { it in '!'..'~' }
