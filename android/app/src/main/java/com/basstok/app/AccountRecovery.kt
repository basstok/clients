package com.basstok.app

import java.net.URI

internal fun httpsAuthenticationOrigin(value: String): String? = runCatching {
    if (value.length > 2048) return null
    val address = URI(value)
    if (address.scheme != "https" || address.host.isNullOrBlank() || address.rawUserInfo != null ||
        address.rawAuthority != address.host + (if (address.port == -1) "" else ":${address.port}") ||
        address.rawPath.isNotEmpty() || address.rawQuery != null || address.rawFragment != null ||
        address.port !in -1..65535 || address.port == 0) return null
    value
}.getOrNull()

internal fun managedAuthenticationOrigin(value: String): String? = runCatching {
    val address = URI(value)
    val hostname = address.host ?: return null
    val label = "[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    if (address.scheme != "https" || address.rawAuthority != hostname ||
        address.rawPath.isNotEmpty() || address.rawQuery != null || address.rawFragment != null ||
        (hostname != "basstok.com" && !hostname.matches(Regex("$label\\.basstok\\.com")))) return null
    value
}.getOrNull()

internal class RecoveryLink private constructor(val origin: String, val token: String) {
    val hostname: String get() = URI(origin).host

    override fun toString(): String = "RecoveryLink(origin=$origin)"

    companion object {
        fun parse(value: String): RecoveryLink? = runCatching {
            if (value.length > 2048) return null
            val address = URI(value)
            if (address.rawPath != "/account" || address.rawFragment != null) return null
            val origin = managedAuthenticationOrigin("${address.scheme}://${address.rawAuthority}") ?: return null
            val query = address.rawQuery ?: return null
            val token = query.removePrefix("recovery_token=")
            if (query == token || !token.matches(Regex("[0-9a-f]{64}"))) return null
            RecoveryLink(origin, token)
        }.getOrNull()
    }
}

data class AccountSecurityState(
    val busy: Boolean = false,
    val error: String? = null,
    val notice: String? = null,
)

internal class EmailSignInLink private constructor(val origin: String, val token: String) {
    override fun toString(): String = "EmailSignInLink(origin=$origin)"

    companion object {
        fun parse(value: String): EmailSignInLink? = runCatching {
            if (value.length > 2048) return null
            val address = URI(value)
            if (address.rawPath != "/account" || address.rawFragment != null) return null
            val origin = httpsAuthenticationOrigin("${address.scheme}://${address.rawAuthority}") ?: return null
            val query = address.rawQuery ?: return null
            val token = query.removePrefix("email_sign_in_token=")
            if (query == token || !token.matches(Regex("[0-9a-f]{64}"))) return null
            EmailSignInLink(origin, token)
        }.getOrNull()
    }
}

internal class PendingEmailSignIn(
    val origin: String, val completion: String, private val generation: Long,
    private val createdAt: Long = System.nanoTime(),
) {
    fun activeWithinMillis(now: Long = System.nanoTime()): Long =
        (now - createdAt).takeIf { it in 0 until 600_000_000_000L }
            ?.let { (600_000_000_000L - it + 999_999L) / 1_000_000L } ?: 0

    fun accepts(link: EmailSignInLink, currentGeneration: Long, now: Long = System.nanoTime()): Boolean =
        origin == link.origin && generation == currentGeneration && activeWithinMillis(now) > 0
}

internal class FounderLink private constructor(val origin: String, val completion: String) {
    override fun toString(): String = "FounderLink(origin=$origin)"

    companion object {
        fun parse(value: String): FounderLink? = runCatching {
            if (value.length > 2048) return null
            val address = URI(value)
            if (address.rawPath != "/account" || address.rawQuery != null) return null
            val origin = managedAuthenticationOrigin("${address.scheme}://${address.rawAuthority}") ?: return null
            val fragment = address.rawFragment ?: return null
            val token = fragment.removePrefix("founder=")
            if (fragment == token || !token.matches(Regex("[0-9a-f]{64}"))) return null
            FounderLink(origin, token)
        }.getOrNull()
    }
}

internal class PendingSessionJoin(
    private val origin: String, private val generation: Long, private val hostname: String,
    val completion: String, private val createdAt: Long = System.nanoTime(),
) {
    fun matches(currentOrigin: String, currentGeneration: Long, currentHostname: String): Boolean =
        origin == currentOrigin && generation == currentGeneration && hostname == currentHostname &&
            System.nanoTime() - createdAt in 0 until 600_000_000_000L
}

internal data class PendingAccountCreation(val hostname: String, val completion: String)

internal enum class InitialAccessState { Restoring, Opening, Unavailable, Ready }

internal const val BasstokHostingOrigin = "https://basstok.com"

internal class PhoneRecoveryProof(val verificationId: String, val completion: String) {
    init {
        require(validAuthenticationToken(verificationId) && validAuthenticationToken(completion))
    }
}

internal data class PhoneRecoveryAccount(val id: String, val hostname: String) {
    val origin = "https://$hostname"

    init {
        require(id.isNotBlank() && id.length <= 128)
        require(origin != BasstokHostingOrigin && managedAuthenticationOrigin(origin) == origin)
    }
}

internal fun preferredPhoneRecoveryAccount(
    matches: List<PhoneRecoveryAccount>, saved: Map<String, String>,
): PhoneRecoveryAccount? = saved.entries.firstNotNullOfOrNull { (origin, id) ->
    matches.firstOrNull { it.origin == origin && it.id == id }
} ?: matches.firstOrNull()

internal fun validAuthenticationToken(value: String): Boolean = value.matches(Regex("[0-9a-f]{64}"))

internal fun personalPhoneNumber(input: String): String? {
    val normalized = buildString {
        input.trim().forEach { char ->
            when (char) {
                '+', in '0'..'9' -> append(char)
                ' ', '-', '(', ')', '.', '\u00a0', '\u2010', '\u2011', '\u202f' -> Unit
                else -> return null
            }
        }
    }
    return normalized.takeIf { it.matches(Regex("\\+[1-9][0-9]{6,14}")) }
}

internal class AccountInvitation private constructor(val origin: String, val token: String) {
    override fun toString(): String = "AccountInvitation(origin=$origin)"

    companion object {
        fun parse(input: String): AccountInvitation? = runCatching {
            require(input.length <= 2048)
            val uri = URI(input)
            require(uri.rawPath == "/account" && uri.rawFragment == null)
            val origin = "https://${uri.rawAuthority}"
            require(uri.scheme == "https" && origin != BasstokHostingOrigin && managedAuthenticationOrigin(origin) == origin)
            val query = requireNotNull(uri.rawQuery)
            val token = query.removePrefix("invitation_token=")
            require(token != query && validAuthenticationToken(token))
            AccountInvitation(origin, token)
        }.getOrNull()
    }
}

// Binding is the recovery completion
// secret or exact current Member session, as selected by the typed operation.
internal enum class PhoneCodeOperation(val path: String) {
    Recover("/api/v1/auth/phone-recovery/request"),
    VerifyMember("/api/v1/member-access/phone/verification"),
}

internal class PhoneCodeRequest(
    val operation: PhoneCodeOperation,
    private val origin: String,
    val number: String,
    val binding: String,
    val voiceCallerIdConsent: Boolean,
) {
    init {
        require(personalPhoneNumber(number) == number && validAuthenticationToken(binding))
        require(httpsAuthenticationOrigin(origin) == origin)
        require(operation != PhoneCodeOperation.Recover || origin == BasstokHostingOrigin)
    }

    fun requestHash(): String {
        val target = URI(origin)
        val canonicalOrigin = buildString {
            append("https://")
            append(target.host.lowercase(java.util.Locale.ROOT))
            if (target.port !in listOf(-1, 443)) append(":").append(target.port)
        }
        val fields = listOf("basstok-sms-v2", canonicalOrigin, operation.path, number, "sms", binding,
            "voice_caller_id_consent=$voiceCallerIdConsent")
        return java.security.MessageDigest.getInstance("SHA-256")
            .digest(fields.joinToString("\n").toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
    }
}

internal fun phoneBase64Url(value: ByteArray): String =
    java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(value)

internal fun androidPhoneKeyId(spki: ByteArray): String {
    require(spki.size == 91)
    return androidPhoneIntegrityHash(spki)
}

internal fun androidPhoneAttestationChallenge(challenge: String): ByteArray {
    require(validAuthenticationToken(challenge))
    return ByteArray(32) { index -> challenge.substring(index * 2, index * 2 + 2).toInt(16).toByte() }
}

internal fun androidPhoneProofMessage(challenge: String, requestHash: String, keyId: String): ByteArray {
    require(validAuthenticationToken(challenge) && validAuthenticationToken(requestHash))
    require(keyId.matches(Regex("[A-Za-z0-9_-]{43}")))
    return "basstok-android-sms-v1\n$challenge\n$requestHash\n$keyId".toByteArray(Charsets.UTF_8)
}

internal fun androidPhoneIntegrityHash(message: ByteArray): String =
    phoneBase64Url(java.security.MessageDigest.getInstance("SHA-256").digest(message))
