package com.basstok.app.model

import java.security.MessageDigest
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

internal fun pushIdentity(value: String): Boolean = value.matches(Regex("[A-Za-z0-9_-]{1,128}"))

internal data class ActivityPushReference(val accountId: String, val memberId: String, val notificationId: String) {
    init { require(listOf(accountId, memberId, notificationId).all(::pushIdentity)) }

    val key: String get() = "$accountId:$memberId:$notificationId"

    companion object {
        fun parse(data: Map<String, String>): ActivityPushReference? = runCatching {
            require(data.keys == setOf("type", "account_id", "member_id", "notification_id"))
            require(data["type"] == "activity")
            ActivityPushReference(data.getValue("account_id"), data.getValue("member_id"), data.getValue("notification_id"))
        }.getOrNull()
    }
}

internal data class ActivityPushTap(val reference: ActivityPushReference, val registrationId: String) {
    init { require(UUID.fromString(registrationId).toString() == registrationId) }
}

internal data class ActivityPushDestination(val binding: PushBinding, val notification: Notification)

internal fun pushBindings(encoded: String, purpose: PushPurpose = PushPurpose.activity): List<PushBinding> = runCatching {
    require(encoded.length <= 12 * 4096)
    val values = JSONArray(encoded)
    require(values.length() <= 12)
    List(values.length()) { index ->
        requireNotNull(PushBinding.parse(values.getJSONObject(index).toString())).also {
            require(it.purpose == purpose)
        }
    }.also { bindings ->
        require(bindings.distinctBy { it.origin }.size == bindings.size)
        require(bindings.distinctBy { it.registrationId }.size == bindings.size)
    }
}.getOrDefault(emptyList())

internal data class PushBinding(val origin: String, val sessionFingerprint: String, val accountId: String,
    val memberId: String, val registrationId: String, val purpose: PushPurpose = PushPurpose.activity) {
    init {
        require(sessionFingerprint.matches(Regex("[0-9a-f]{64}")))
        require(pushIdentity(accountId) && pushIdentity(memberId))
        require(UUID.fromString(registrationId).toString() == registrationId)
    }
    fun accepts(reference: ActivityPushReference) = purpose == PushPurpose.activity &&
        reference.accountId == accountId && reference.memberId == memberId
    fun restores(sessionOrigin: String, token: String, currentOrigin: String?, expectedPurpose: PushPurpose) =
        purpose == expectedPurpose && origin.startsWith("https://") && origin == sessionOrigin && origin == currentOrigin &&
            sessionFingerprint == pushSessionFingerprint(sessionOrigin, token)
    fun json() = JSONObject().put("origin", origin).put("session_fingerprint", sessionFingerprint)
        .put("account_id", accountId).put("member_id", memberId).put("registration_id", registrationId)
        .put("purpose", purpose.name)
    companion object {
        fun parse(value: String): PushBinding? = runCatching {
            require(value.length <= 4096)
            val json = JSONObject(value)
            PushBinding(json.getString("origin"), json.getString("session_fingerprint"), json.getString("account_id"),
                json.getString("member_id"), json.getString("registration_id"), PushPurpose.valueOf(json.strictString("purpose")))
        }.getOrNull()
    }
}

internal enum class PushPurpose { activity, phone_call }

internal data class PushRegistrationMetadata(val id: String, val platform: String, val purpose: PushPurpose)

internal fun pushRegistrationMetadata(value: JSONObject): PushRegistrationMetadata {
    val id = value.strictString("id")
    require(UUID.fromString(id).toString() == id)
    val platform = value.strictString("platform")
    require(platform == "Android" || platform == "Ios")
    return PushRegistrationMetadata(id, platform, PushPurpose.valueOf(value.strictString("purpose")))
}

internal fun pushSessionFingerprint(origin: String, token: String): String = MessageDigest.getInstance("SHA-256")
    .digest("$origin\n$token".toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }

internal fun Notification.validPushTarget(reference: ActivityPushReference): Boolean = id == reference.notificationId && when (kind) {
    "ContentComment" -> contentId?.let(::pushIdentity) == true && commentId?.let(::pushIdentity) == true && chatId == null && messageId == null
    "Message" -> chatId?.let(::pushIdentity) == true && messageId?.let(::pushIdentity) == true && contentId == null && commentId == null
    else -> false
}

internal fun notificationPreferences(value: JSONObject): Boolean =
    (value.get("optional_notifications_enabled") as? Boolean) ?: error("Invalid notification preferences")

internal fun pushSeen(value: String): List<String> = value.takeLast(64 * 65).split('\n')
    .filter { it.matches(Regex("[0-9a-f]{64}")) }.distinct().takeLast(64)

internal suspend fun authorizedActivityPush(
    reference: ActivityPushReference,
    binding: PushBinding,
    current: () -> Boolean,
    account: suspend () -> String,
    member: suspend () -> String,
    read: suspend (String) -> Notification,
): Notification? {
    if (!binding.accepts(reference) || !current()) return null
    if (account() != reference.accountId || !current()) return null
    if (member() != reference.memberId || !current()) return null
    return read(reference.notificationId).takeIf { current() && it.validPushTarget(reference) }
}
