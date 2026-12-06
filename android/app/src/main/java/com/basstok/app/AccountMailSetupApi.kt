package com.basstok.app

import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.ownedMailbox
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONObject
import java.util.Locale

private const val ReceivingPath = "/api/v1/mailbox/receiving"
private const val SendingPath = "/api/v1/mailbox/sending"
private const val MailSetupResponseLimit = 64 * 1024

internal data class AccountMailConnection(val address: String, val method: MailboxSetupMethod)
internal data class AccountMailServer(val host: String, val username: String, val port: Int, val security: SmtpSecurity? = null)
internal data class AccountMailReceiving(
    val googleAvailable: Boolean,
    val microsoftAvailable: Boolean,
    val connection: AccountMailConnection?,
    val authorization: AccountMailAuthorization?,
    val hints: AccountMailServer?,
) {
    fun available(provider: MailboxProvider): Boolean = when (provider) {
        MailboxProvider.google -> googleAvailable
        MailboxProvider.microsoft -> microsoftAvailable
    }
}

internal data class AccountMailSending(val inventory: MailSending, val hints: AccountMailServer?)

internal fun accountMailAddress(input: String): String? = newMessageEmailAddress(input)?.let {
    it.substringBefore('@') + "@" + it.substringAfter('@').lowercase(Locale.ROOT)
}

internal fun accountMailHost(input: String): Boolean = input.toByteArray().size <= 253 &&
    input.split('.').size >= 2 && input.split('.').all { it.matches(Regex("[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?")) }

internal fun accountMailCredential(value: String, maxBytes: Int): Boolean =
    value.isNotEmpty() && value.toByteArray().size <= maxBytes && value.none { it.isISOControl() }

private fun JSONObject.accountMailHints(address: String?, sending: Boolean): AccountMailServer? =
    optionalObject("setup")?.let {
        // A current OAuth authorization may include unsolicited address hints.
        if (address == null) return@let null
        require(accountMailAddress(it.strictString("address")) == address)
        val security = if (sending) SmtpSecurity.entries.single { item -> item.wire == it.strictString("security") } else null
        AccountMailServer(it.strictString("host").also { host -> require(host.length <= 253) },
            it.strictString("username").also { name -> require(name.length <= 512) },
            (it.get("port") as Int).also { port -> require(port in 1..65535) }, security)
    }

internal fun accountMailReceiving(json: JSONObject, address: String? = null): AccountMailReceiving {
    require(json.requiredBoolean("can_manage"))
    return AccountMailReceiving(
        json.requiredBoolean("google_available"), json.requiredBoolean("microsoft_available"),
        json.optionalObject("connection")?.let {
            require(it.strictString("connection_id").matches(Regex("[0-9a-f]{64}")))
            AccountMailConnection(requireNotNull(accountMailAddress(it.strictString("address"))),
                MailboxSetupMethod.valueOf(it.strictString("method")).also { method -> require(method != MailboxSetupMethod.unavailable) })
        },
        json.optionalObject("authorization")?.let {
            val expires = it.get("expires_at")
            require(expires is Long || expires is Int)
            AccountMailAuthorization(it.strictString("id"), MailboxProvider.valueOf(it.strictString("provider")),
                it.optionalStrictString("address"), it.requiredBoolean("sending"),
                MailboxConsentState.valueOf(it.strictString("stage")), (expires as Number).toLong(),
                it.strictString("return_url"), it.optionalStrictString("authorize_url"))
        }, json.accountMailHints(address, sending = false),
    )
}

// All operations use the current
// human session's private Mailbox. No Chat, principal selector or credential
// appears in a browser URL or these request paths.
internal class AccountMailSetupSession(
    private val model: BasstokViewModel,
    val owner: MemberIdentity,
    private val fence: PresentationAuthorityFence,
) {
    private var mailbox: OwnedMailbox? = null

    fun requireCurrent() {
        if (model.communicationOwner() != owner || model.presentationAuthorityFence() != fence) throw CancellationException()
    }

    private suspend fun <T> withMailbox(create: Boolean = false, perform: suspend BasstokApi.() -> T): T? {
        requireCurrent()
        val result = model.communication(owner) {
            val known = mailbox
            val found = try {
                ownedMailbox(owner)
            } catch (failure: ApiFailure) {
                if (failure.status != 404) throw failure
                if (known != null) throw failure
                requireCurrent()
                currentCoroutineContext().ensureActive()
                if (create) ownedMailbox(owner, create = true) else return@communication null
            }
            requireCurrent()
            currentCoroutineContext().ensureActive()
            if (known != null && found != known) throw CancellationException()
            mailbox = found
            perform()
        }
        requireCurrent()
        return result
    }

    suspend fun receiving(address: String? = null): AccountMailReceiving? =
        withMailbox { readAccountReceiving(address) }

    suspend fun sending(address: String? = null): AccountMailSending? =
        withMailbox { readAccountSending(address) }

    suspend fun authorize(provider: MailboxProvider, send: Boolean): AccountMailReceiving =
        requireNotNull(withMailbox(create = true) {
            val current = readAccountReceiving()
            if (!current.available(provider) || current.connection != null || current.authorization != null) {
                return@withMailbox current
            }
            changeAccountReceiving("$ReceivingPath/${provider.name}", "POST", JSONObject().put("sending", send))
                .also {
                    val authorization = requireNotNull(it.authorization)
                    require(authorization.provider == provider && authorization.sending == send && authorization.address == null &&
                        authorization.stage == MailboxConsentState.awaiting_provider)
                }
        })

    suspend fun finish(
        expected: AccountMailAuthorization, consumedId: String?, consume: (String) -> Unit,
    ): AccountMailReceiving = requireNotNull(withMailbox {
        val current = readAccountReceiving()
        val authorization = current.authorization
        if (current.connection != null || !current.available(expected.provider) ||
            authorization?.readyToComplete(expected, consumedId, System.currentTimeMillis() / 1000) != true) {
            return@withMailbox current
        }
        requireCurrent()
        currentCoroutineContext().ensureActive()
        consume(authorization.id) // Never automatically replay an uncertain exchange.
        changeAccountReceiving("$ReceivingPath/${authorization.provider.name}/complete", "POST",
            JSONObject().put("authorization_id", authorization.id)).also { result ->
            val connection = requireNotNull(result.connection)
            require(connection.method.provider == authorization.provider &&
                (authorization.address == null || connection.address == accountMailAddress(authorization.address)))
        }
    })

    suspend fun cancel(expected: AccountMailAuthorization): AccountMailReceiving = requireNotNull(withMailbox {
        val current = readAccountReceiving()
        if (current.authorization?.sameAttempt(expected) != true) return@withMailbox current
        changeAccountReceiving("$ReceivingPath/${expected.provider.name}", "DELETE",
            JSONObject().put("authorization_id", expected.id))
    })

    suspend fun connectImap(address: String, host: String, username: String, password: String, port: Int): AccountMailReceiving =
        requireNotNull(withMailbox(create = true) {
            val current = readAccountReceiving()
            require(current.connection == null && current.authorization == null)
            changeAccountReceiving(ReceivingPath, "PUT", JSONObject().put("address", address).put("host", host)
                .put("username", username).put("password", password).put("port", port).put("coverage", "folders_except_junk"))
                .also { require(it.connection == AccountMailConnection(address, MailboxSetupMethod.imap)) }
        })

    suspend fun connectSmtp(address: String, input: CommunityEmailInput): AccountMailSending =
        requireNotNull(withMailbox(create = true) {
            val current = readAccountSending(null)
            require(current.inventory.senders.none { it.method == "smtp" && accountMailAddress(it.address) == address })
            requireCurrent()
            currentCoroutineContext().ensureActive()
            val json = request(SendingPath, auth = true, method = "PUT", expectedStatus = 200, maximumBodyBytes = 16 * 1024,
                maximumResponseBytes = MailSetupResponseLimit,
                body = JSONObject().put("connection_id", "").put("configuration", input.requestBody()))
            AccountMailSending(mailSenders(json), null).also {
                require(it.inventory.senders.any { sender -> sender.method == "smtp" && accountMailAddress(sender.address) == address })
            }
        })

    private suspend fun BasstokApi.readAccountReceiving(address: String? = null): AccountMailReceiving =
        accountMailReceiving(request(ReceivingPath, query = mapOf("address" to address), auth = true,
            expectedStatus = 200, maximumResponseBytes = MailSetupResponseLimit), address)

    private suspend fun BasstokApi.readAccountSending(address: String?): AccountMailSending {
        val json = request(SendingPath, query = mapOf("address" to address), auth = true,
            expectedStatus = 200, maximumResponseBytes = MailSetupResponseLimit)
        return AccountMailSending(mailSenders(json), json.accountMailHints(address, sending = true))
    }

    private suspend fun BasstokApi.changeAccountReceiving(path: String, method: String, body: JSONObject): AccountMailReceiving {
        requireCurrent()
        currentCoroutineContext().ensureActive()
        return accountMailReceiving(request(path, method = method, body = body, auth = true, expectedStatus = 200,
            maximumBodyBytes = 8192, maximumResponseBytes = MailSetupResponseLimit))
    }
}
