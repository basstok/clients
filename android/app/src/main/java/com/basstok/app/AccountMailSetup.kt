package com.basstok.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.maxLength
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.basstok.app.api.ApiFailure
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

private class AccountMailBrowserAttempt(val expected: AccountMailAuthorization, val openedAfter: Long)
private enum class ManualMailMode { Receiving, Sending }

private class MailServerDraft(private val defaultPort: String) {
    var host by mutableStateOf("")
    var username by mutableStateOf("")
    var port by mutableStateOf(defaultPort)
    val passwordField = TextFieldState()
    var password: String
        get() = passwordField.text.toString()
        set(value) { passwordField.edit { replace(0, length, value) } }
    var security by mutableStateOf(SmtpSecurity.StartTls)

    fun reset() {
        host = ""
        username = ""
        port = defaultPort
        password = ""
        security = SmtpSecurity.StartTls
    }

    fun apply(hints: AccountMailServer) {
        host = host.ifBlank { hints.host }
        username = username.ifBlank { hints.username }
        port = hints.port.toString()
        hints.security?.let { security = it }
        password = ""
    }

    fun canConnect(address: String?, sending: Boolean): Boolean {
        val user = username.ifBlank { address.orEmpty() }.trim()
        val selectedPort = port.toIntOrNull() ?: return false
        return address != null && accountMailHost(host.trim()) && selectedPort in 1..65535 &&
            accountMailCredential(user, if (sending) 512 else 320) && (!sending || user.all { it in '!'..'~' }) &&
            accountMailCredential(password, if (sending) 1024 else 4096)
    }
}


@Composable
internal fun AccountMailSetup(
    session: AccountMailSetupSession,
    provider: MailboxProvider?,
    title: String,
    returnLink: DeepLinkRequest?,
    close: () -> Unit,
    openEmail: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val browser = LocalUriHandler.current
    val focus = LocalFocusManager.current
    val latestLink by rememberUpdatedState(returnLink)
    var ready by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var problem by remember { mutableIntStateOf(0) }
    var needsRead by remember { mutableStateOf(false) }
    var receiving by remember { mutableStateOf<AccountMailReceiving?>(null) }
    var sending by remember { mutableStateOf<AccountMailSending?>(null) }
    var requestedSending by rememberSaveable { mutableStateOf(false) }
    var consumedId by rememberSaveable { mutableStateOf<String?>(null) }
    var browserAttempt by remember { mutableStateOf<AccountMailBrowserAttempt?>(null) }
    var backgrounded by remember { mutableStateOf(false) }

    var address by rememberSaveable { mutableStateOf("") }
    var manualMode by rememberSaveable { mutableStateOf(ManualMailMode.Receiving) }
    val incoming = remember { MailServerDraft("993") }
    val outgoing = remember { MailServerDraft("587") }
    val normalizedAddress = accountMailAddress(address)
    val canAct = ready && !busy && !needsRead

    fun clearPasswords() {
        incoming.password = ""
        outgoing.password = ""
    }

    fun run(error: Int = R.string.account_mail_read_failed, action: suspend () -> Unit) {
        if (busy) return
        busy = true
        problem = 0
        scope.launch {
            try {
                session.requireCurrent()
                action()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                session.requireCurrent()
                if (failure is ApiFailure && failure.isDefinitivePresentationClosure) {
                    receiving = null
                    sending = null
                    browserAttempt = null
                    clearPasswords()
                    ready = false
                }
                problem = error
                needsRead = true
            } finally {
                busy = false
            }
        }
    }

    fun read() = run {
        receiving = session.receiving()
        if (provider == null) sending = session.sending()
        ready = true
        needsRead = false
    }
    LaunchedEffect(session) { read() }

    fun openBrowser(authorization: AccountMailAuthorization) {
        session.requireCurrent()
        check(authorization.provider == provider && authorization.expiresAt > System.currentTimeMillis() / 1000)
        val url = requireNotNull(authorization.authorizeUrl)
        backgrounded = false
        browserAttempt = AccountMailBrowserAttempt(authorization, latestLink?.sequence ?: 0)
        try {
            browser.openUri(url)
        } catch (_: Exception) {
            browserAttempt = null
            problem = R.string.account_mail_browser_failed
        }
    }

    fun reconcile(expected: AccountMailAuthorization) = run(R.string.account_mail_signin_unconfirmed) {
        var dispatched = false
        val result = session.finish(expected, consumedId) {
            consumedId = it
            dispatched = true
        }
        receiving = result
        ready = true
        needsRead = false
        if (result.authorization?.sameAttempt(expected) != true || dispatched) browserAttempt = null
        if (dispatched) openEmail()
    }

    // The Android App Link and ordinary browser return both wake the existing
    // workspace. Only a current ready server authorization can cause a POST.
    LaunchedEffect(returnLink?.sequence) {
        val link = returnLink ?: return@LaunchedEffect
        val attempt = browserAttempt ?: return@LaunchedEffect
        if (link.sequence > attempt.openedAfter && attempt.expected.acceptsWake(link.uri.toString())) {
            reconcile(attempt.expected)
        }
    }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) {
        clearPasswords()
        if (browserAttempt != null) backgrounded = true
    }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        if (backgrounded) {
            backgrounded = false
            browserAttempt?.let { reconcile(it.expected) }
        }
    }
    BackHandler { if (!busy) { clearPasswords(); close() } }

    Column(Modifier.fillMaxSize().imePadding().verticalScroll(rememberScrollState()).padding(16.dp)
        .testTag("account-mail-setup"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            Text(title, style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
            TextButton(onClick = { clearPasswords(); close() }, enabled = !busy) { Text(localized("Back")) }
        }
        if (problem != 0) Text(stringResource(problem), color = MaterialTheme.colorScheme.error)
        if ((!ready || needsRead) && !busy) TextButton(onClick = ::read) { Text(localized("Retry")) }
        if (!ready) {
            if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            return@Column
        }
        val connection = receiving?.connection
        val pending = receiving?.authorization
        if (provider != null) {
            when {
                connection != null -> {
                    ListItem(headlineContent = { Text(stringResource(R.string.account_mail_connected_receiving)) },
                        supportingContent = { Text(connection.address) })
                    TextButton(onClick = openEmail) { Text(stringResource(R.string.account_mail_open_email)) }
                }
                pending != null -> {
                    if (pending.provider != provider) {
                        Text(stringResource(R.string.account_mail_other_pending))
                    } else {
                        val uncertain = pending.stage == MailboxConsentState.exchanging || consumedId == pending.id
                        Text(stringResource(if (uncertain) R.string.account_mail_signin_unconfirmed else R.string.account_mail_finish_browser))
                        if (pending.stage == MailboxConsentState.awaiting_provider && !uncertain &&
                            pending.expiresAt > System.currentTimeMillis() / 1000) {
                            Button(onClick = { run {
                                val current = session.receiving()
                                receiving = current
                                if (current?.available(provider) == true) {
                                    current.authorization?.takeIf { it.sameAttempt(pending) &&
                                        it.stage == MailboxConsentState.awaiting_provider }?.let(::openBrowser)
                                }
                            } }, enabled = canAct, modifier = Modifier.testTag("account-mail-continue-browser")) {
                                Text(stringResource(R.string.account_mail_continue_browser))
                            }
                        }
                        TextButton(onClick = { reconcile(pending) }, enabled = !busy,
                            modifier = Modifier.testTag("account-mail-check")) { Text(stringResource(R.string.account_mail_check)) }
                        TextButton(onClick = { run {
                            receiving = session.cancel(pending)
                            browserAttempt = null
                        } }, enabled = canAct) { Text(stringResource(R.string.account_mail_cancel_signin)) }
                    }
                }
                receiving?.available(provider) == false -> Text(stringResource(R.string.account_mail_provider_unavailable))
                else -> {
                    Text(stringResource(R.string.account_mail_provider_read_disclosure))
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text(stringResource(R.string.account_mail_also_send), Modifier.weight(1f))
                        Switch(checked = requestedSending, onCheckedChange = { requestedSending = it }, enabled = !busy,
                            modifier = Modifier.testTag("account-mail-oauth-sending"))
                    }
                    Button(onClick = {
                        val send = requestedSending
                        run(R.string.account_mail_signin_start_failed) {
                            val result = session.authorize(provider, send)
                            receiving = result
                            result.authorization?.takeIf {
                                it.provider == provider && it.sending == send && it.address == null &&
                                    it.stage == MailboxConsentState.awaiting_provider
                            }?.let(::openBrowser)
                        }
                    }, enabled = canAct, modifier = Modifier.fillMaxWidth().testTag("account-mail-signin")) {
                        Text(stringResource(R.string.account_mail_signin, title))
                    }
                }
            }
        } else {
            val usingSmtp = manualMode == ManualMailMode.Sending
            val draft = if (usingSmtp) outgoing else incoming
            val smtp = sending?.inventory?.senders?.firstOrNull {
                it.method == "smtp" && normalizedAddress != null && accountMailAddress(it.address) == normalizedAddress
            }
            val alreadyConnected = if (usingSmtp) smtp != null else connection != null
            SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                SegmentedButton(selected = !usingSmtp, onClick = { manualMode = ManualMailMode.Receiving },
                    shape = SegmentedButtonDefaults.itemShape(index = 0, count = 2), enabled = !busy,
                    label = { Text(stringResource(R.string.account_mail_receiving)) })
                SegmentedButton(selected = usingSmtp, onClick = { manualMode = ManualMailMode.Sending },
                    shape = SegmentedButtonDefaults.itemShape(index = 1, count = 2), enabled = !busy,
                    label = { Text(stringResource(R.string.account_mail_sending)) })
            }
            OutlinedTextField(address, {
                address = it.take(254)
                incoming.reset()
                outgoing.reset()
            }, enabled = !busy,
                label = { Text(localized("Email address")) }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email),
                modifier = Modifier.fillMaxWidth().testTag("account-mail-address"))
            if (alreadyConnected) {
                val connectedAddress = if (usingSmtp) smtp?.address else connection?.address
                ListItem(headlineContent = { Text(stringResource(if (usingSmtp) R.string.account_mail_connected_sending
                    else R.string.account_mail_connected_receiving)) },
                    supportingContent = { connectedAddress?.let { Text(it) } })
                TextButton(onClick = openEmail) { Text(stringResource(R.string.account_mail_open_email)) }
            } else if (!usingSmtp && pending != null) {
                Text(stringResource(R.string.account_mail_other_pending))
            } else {
                Text(stringResource(if (usingSmtp) R.string.account_mail_smtp_disclosure else R.string.account_mail_imap_disclosure))
                if (receiving != null || sending != null) {
                    TextButton(enabled = canAct && normalizedAddress != null && draft.host.isBlank() && draft.password.isEmpty(),
                        onClick = { run {
                            val input = requireNotNull(normalizedAddress)
                            val hints = if (usingSmtp) session.sending(input)?.hints else session.receiving(input)?.hints
                            hints?.let(draft::apply)
                        } }) { Text(stringResource(R.string.account_mail_find_settings)) }
                }
                ManualMailFields(draft, normalizedAddress, usingSmtp, !busy)
                Button(onClick = {
                    if (busy || !draft.canConnect(normalizedAddress, usingSmtp)) return@Button
                    val input = requireNotNull(normalizedAddress)
                    val host = draft.host.trim()
                    val username = draft.username.ifBlank { input }.trim()
                    val password = draft.password
                    val port = draft.port.toInt()
                    val security = draft.security
                    clearPasswords()
                    focus.clearFocus()
                    run(R.string.account_mail_save_unconfirmed) {
                        if (usingSmtp) sending = session.connectSmtp(input,
                            CommunityEmailInput(SmtpEndpoint(input, host, port, security), username, password))
                        else receiving = session.connectImap(input, host, username, password, port)
                    }
                }, enabled = canAct && draft.canConnect(normalizedAddress, usingSmtp),
                    modifier = Modifier.fillMaxWidth().testTag("account-mail-connect")) {
                    Text(stringResource(R.string.account_mail_connect))
                }
            }
        }
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
    }
}

@Composable
private fun ManualMailFields(draft: MailServerDraft, address: String?, sending: Boolean, enabled: Boolean) {
    OutlinedTextField(draft.host, { draft.host = it.take(253); draft.password = "" }, enabled = enabled,
        label = { Text(stringResource(if (sending) R.string.account_mail_smtp_server else R.string.account_mail_imap_server)) },
        singleLine = true, modifier = Modifier.fillMaxWidth().testTag("account-mail-host"))
    OutlinedTextField(draft.username, { draft.username = it.take(512); draft.password = "" }, enabled = enabled,
        label = { Text(localized("Username")) }, placeholder = { Text(address.orEmpty()) },
        singleLine = true, modifier = Modifier.fillMaxWidth())
    OutlinedTextField(draft.port, { draft.port = it.filter { char -> char in '0'..'9' }.take(5) }, enabled = enabled,
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
        label = { Text(localized("Port")) }, singleLine = true, modifier = Modifier.fillMaxWidth())
    if (sending) {
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
            SmtpSecurity.entries.forEachIndexed { index, security ->
                SegmentedButton(selected = draft.security == security, onClick = {
                    val oldDefault = if (draft.security == SmtpSecurity.Tls) "465" else "587"
                    if (draft.port == oldDefault) draft.port = if (security == SmtpSecurity.Tls) "465" else "587"
                    draft.security = security
                }, shape = SegmentedButtonDefaults.itemShape(index, SmtpSecurity.entries.size), enabled = enabled,
                    label = { Text(if (security == SmtpSecurity.Tls) "TLS" else "STARTTLS") })
            }
        }
    }
    OutlinedSecureTextField(state = draft.passwordField, enabled = enabled,
        inputTransformation = InputTransformation.maxLength(4096), textObfuscationMode = TextObfuscationMode.Hidden,
        label = { Text(stringResource(R.string.account_mail_app_password)) },
        modifier = Modifier.fillMaxWidth().testTag("account-mail-password"))
}
