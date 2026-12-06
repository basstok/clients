package com.basstok.app

import com.basstok.app.model.MailboxConsentState
import com.basstok.app.model.MailboxProvider
import com.basstok.app.model.newMessageEmailAddress
import java.net.URI
import java.net.URLDecoder


// An App Link contains only a result. A current owner's exact server
// authorization is the only basis for completing an exchange.
internal class AccountMailAuthorization(
    val id: String,
    val provider: MailboxProvider,
    val address: String?,
    val sending: Boolean,
    val stage: MailboxConsentState,
    val expiresAt: Long,
    val returnUrl: String,
    val authorizeUrl: String?,
) {
    init {
        require(id.matches(OAuthReference) && expiresAt in 1L..253_402_300_799L)
        require(address == null || newMessageEmailAddress(address) == address)
        require(returnUrl == "https://basstok.com/oauth/mailbox/${provider.name}/return")
        if (stage == MailboxConsentState.awaiting_provider) {
            validateAuthorizeUrl(requireNotNull(authorizeUrl))
        } else {
            require(authorizeUrl.isNullOrEmpty())
        }
    }

    fun sameAttempt(other: AccountMailAuthorization): Boolean =
        id == other.id && provider == other.provider && address == other.address &&
            sending == other.sending && expiresAt == other.expiresAt && returnUrl == other.returnUrl

    fun acceptsWake(value: String): Boolean =
        value == "$returnUrl?result=received" || value == "$returnUrl?result=denied"

    fun readyToComplete(expected: AccountMailAuthorization, consumedId: String?, now: Long): Boolean =
        sameAttempt(expected) && stage == MailboxConsentState.ready && expiresAt > now && id != consumedId

    private fun validateAuthorizeUrl(value: String) {
        require(value.length in 1..8192)
        val url = URI(value)
        val google = provider == MailboxProvider.google
        val host = if (google) "accounts.google.com" else "login.microsoftonline.com"
        val path = if (google) "/o/oauth2/v2/auth" else "/common/oauth2/v2.0/authorize"
        require(url.scheme == "https" && url.rawAuthority == host && url.rawPath == path && url.rawFragment == null)
        val fields = requireNotNull(url.rawQuery).split('&', limit = 17)
        require(fields.size <= 16)
        val query = buildMap {
            fields.forEach { field ->
                val pair = field.split('=', limit = 2)
                require(pair.size == 2)
                val name = URLDecoder.decode(pair[0], "UTF-8")
                val decoded = URLDecoder.decode(pair[1], "UTF-8")
                require(name !in this && decoded.isNotEmpty())
                put(name, decoded)
            }
        }
        val common = setOf("client_id", "response_type", "redirect_uri", "scope", "prompt",
            "state", "code_challenge_method", "code_challenge")
        val providerKeys = if (google) setOf("access_type", "include_granted_scopes") else setOf("response_mode")
        val hintKeys = if (address == null) emptySet() else setOf("login_hint")
        require(query.keys == common + providerKeys + hintKeys)
        require(query.getValue("client_id").length <= 512 && query["response_type"] == "code" &&
            query["redirect_uri"] == returnUrl.removeSuffix("return") + "callback" &&
            query["prompt"] == "consent" && query["login_hint"] == address &&
            query["state"] == id && query["code_challenge_method"] == "S256" &&
            query.getValue("code_challenge").matches(OAuthReference))
        val scopes = query.getValue("scope").split(' ').map {
            if (google) it else it.removePrefix("https://graph.microsoft.com/")
        }
        val expected = if (google) {
            require(query["access_type"] == "offline" && query["include_granted_scopes"] == "false")
            listOf("https://www.googleapis.com/auth/gmail.readonly") +
                if (sending) listOf("https://www.googleapis.com/auth/gmail.send") else emptyList()
        } else {
            require(query["response_mode"] == "query")
            listOf("offline_access", "User.Read", "Mail.Read") + if (sending) listOf("Mail.Send") else emptyList()
        }
        require(scopes.size == expected.size && scopes.toSet() == expected.toSet())
    }

    private companion object {
        val OAuthReference = Regex("[A-Za-z0-9_-]{43}")
    }
}
