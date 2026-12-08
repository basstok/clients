package com.basstok.app

import android.os.Build
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch


@Composable
internal fun AuthenticationForm(
    state: AppState, model: BasstokViewModel, create: Boolean = false,
    invitation: AccountInvitation? = null, joinInitially: Boolean = true,
    allowJoin: Boolean = true, done: () -> Unit,
) {
    var joining by remember(invitation, allowJoin) { mutableStateOf(create || invitation != null && joinInitially && allowJoin) }
    val joinTitle = if (state.serverUrl == "https://basstok.com") "Start using Basstok" else "Join this community"
    var recovering by remember { mutableStateOf(false) }
    var hostname by remember { mutableStateOf("") }
    var email by remember { mutableStateOf("") }
    var proof by remember { mutableStateOf("") }
    var pasteLink by remember { mutableStateOf(false) }
    val context = LocalContext.current
    val pendingHostname = model.pendingCreationHostname
    if (recovering) {
        Text(localized("Recover your account"), style = MaterialTheme.typography.titleLarge)
        if (Build.VERSION.SDK_INT < 28) Text(localized("Passkeys require Android 9 or later."))
        Text(localized("Use the recovery email you previously verified. Recovery replaces your passkeys and signs you out on all devices."))
        OutlinedTextField(email, { email = it.take(254) }, label = { Text(localized("Recovery email")) }, singleLine = true)
        Button(onClick = { model.requestRecovery(email) }, enabled = !state.busy && email.isNotBlank()) { Text(localized("Send recovery email")) }
        Text(localized("Open the recovery link from your email to create a replacement passkey in this app."))
        TextButton(onClick = { pasteLink = !pasteLink }, enabled = !state.busy) { Text(localized("Link didn’t open the app?")) }
        if (pasteLink) {
            OutlinedTextField(proof, { proof = it.take(2048) }, label = { Text(localized("Recovery link from your email")) })
            Button(onClick = { model.replacePasskey(context, proof) { proof = ""; recovering = false; joining = false } },
                enabled = !state.busy && Build.VERSION.SDK_INT >= 28 && RecoveryLink.parse(proof.trim()) != null) { Text(localized("Create replacement passkey")) }
        }
        TextButton(onClick = { proof = ""; recovering = false }, enabled = !state.busy) { Text(localized("Back to sign in")) }
    } else if (joining) {
        Text(localized(if (create) "Add account" else joinTitle), style = MaterialTheme.typography.titleLarge)
        if (create && pendingHostname != null) {
            Text(pendingHostname.ifEmpty { localized("Personal account") })
            Text(localized("Creation is not confirmed. Retry to continue."))
        }
        if (create && pendingHostname == null) OutlinedTextField(hostname, { hostname = it.lowercase().take(63) },
            label = { Text(localized("Account address")) }, suffix = { Text(".basstok.com") }, singleLine = true)
        if (!create) invitation?.let { Text(java.net.URI(it.origin).host) }
        Button(onClick = {
            model.join(if (create) pendingHostname ?: if (hostname.isNotEmpty()) "$hostname.basstok.com" else "" else "",
                createAccount = create, invitation = invitation, done = done)
        }, enabled = !state.busy &&
            (!create || pendingHostname != null || hostname.matches(Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"))),
            modifier = Modifier.testTag("join-community")) { Text(localized(if (create) if (pendingHostname == null) "Add account" else "Retry" else joinTitle)) }
        if (!create) TextButton(onClick = { joining = false }, enabled = !state.busy) { Text(localized("Already a member? Sign in")) }
    } else {
        Text(localized("Welcome back"), style = MaterialTheme.typography.titleLarge)
        OutlinedTextField(email, { email = it.take(254) }, label = { Text(localized("Email address")) }, singleLine = true,
            keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(keyboardType = androidx.compose.ui.text.input.KeyboardType.Email))
        Button(onClick = { model.requestEmailSignIn(email) }, enabled = !state.busy && email.isNotBlank()) { Text(localized("Email a sign-in link")) }
        TextButton(onClick = { pasteLink = !pasteLink }) { Text(localized("Paste sign-in link")) }
        if (pasteLink) {
            OutlinedTextField(proof, { proof = it.take(2048) }, label = { Text(localized("Sign-in link from your email")) })
            Button(onClick = { EmailSignInLink.parse(proof.trim())?.let { model.completeEmailSignIn(it, done) } },
                enabled = !state.busy && EmailSignInLink.parse(proof.trim()) != null) { Text(localized("Sign in")) }
        }
        OutlinedButton(onClick = { model.authenticate(context, PasskeyAction.SignIn, done = done) },
            enabled = !state.busy && Build.VERSION.SDK_INT >= 28, modifier = Modifier.testTag("sign-in-passkey")) { Text(localized("Use phone or device")) }
        Text(localized("Use a saved passkey with your device’s unlock method."))
        if (Build.VERSION.SDK_INT < 28) Text(localized("Passkeys require Android 9 or later."))
        if (allowJoin && state.serverUrl != BasstokHostingOrigin) {
            TextButton(onClick = { joining = true }, enabled = !state.busy) { Text(localized("New here? Join")) }
        }
        TextButton(onClick = { recovering = true }, enabled = !state.busy) { Text(localized("Lost your passkey?")) }
    }
    if (state.busy) CircularProgressIndicator(Modifier.size(24.dp))
    state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
    state.notice?.let { Text(it) }
}

@Composable
internal fun AccountNameFields(model: BasstokViewModel, onSaved: (com.basstok.app.model.Member) -> Unit = {}) {
    var expanded by remember { mutableStateOf(false) }
    var name by remember { mutableStateOf("") }
    var currentName by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    TextButton(onClick = { expanded = !expanded }, enabled = !busy,
        modifier = Modifier.testTag("edit-account-name")) { Text(localized("Display name")) }
    if (expanded) {
        LaunchedEffect(reload) {
            busy = true
            error = null
            try {
                currentName = model.currentMemberProfile().displayName
                name = currentName.orEmpty()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) { error = failure.localizedMessage ?: localized("Retry") }
            finally { busy = false }
        }
        if (busy) CircularProgressIndicator(Modifier.size(24.dp))
        error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        if (currentName == null) {
            TextButton(onClick = { reload++ }, enabled = !busy) { Text(localized("Retry")) }
        } else {
            OutlinedTextField(name, { name = it.take(256) }, label = { Text(localized("Display name")) },
                enabled = !busy, singleLine = true, modifier = Modifier.testTag("account-name-input"))
            val submittedName = name.trim()
            Button(onClick = {
                scope.launch {
                    busy = true
                    error = null
                    try {
                        currentName = model.updateAccountName(submittedName).also(onSaved).displayName
                        name = currentName.orEmpty()
                        expanded = false
                    } catch (cancelled: CancellationException) { throw cancelled }
                    catch (failure: Exception) { error = failure.localizedMessage ?: localized("Retry") }
                    finally { busy = false }
                }
            }, enabled = !busy && submittedName.isNotEmpty() && submittedName.toByteArray(Charsets.UTF_8).size <= 256 &&
                submittedName != currentName, modifier = Modifier.testTag("save-account-name")) { Text(localized("Save")) }
        }
    } else {
        currentName?.let { Text(it) }
    }
}

@Composable
internal fun FounderLinkDialog(link: FounderLink, state: AppState, model: BasstokViewModel, close: () -> Unit) {
    AlertDialog(onDismissRequest = { if (!state.busy) close() },
        title = { Text(localized("Join this community")) },
        text = { Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(java.net.URI(link.origin).host)
            Text(localized("No passkey or email needed. You can save access later in Account security."))
            if (state.signedIn) Text(localized("Sign out before signing in to another account."))
            state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        } },
        confirmButton = { TextButton(onClick = { model.completeFounder(link, close) },
            enabled = !state.busy && !state.signedIn) { Text(localized("Join this community")) } },
        dismissButton = { TextButton(onClick = close, enabled = !state.busy) { Text(localized("Cancel")) } })
}

@Composable
internal fun EmailSignInLinkDialog(
    link: EmailSignInLink, state: AppState, model: BasstokViewModel, forCopy: Boolean = false, close: () -> Unit,
) {
    val denial = if (forCopy) model.custodyEmailSignInDenial(link) else model.emailSignInDenial(link)
    EmailSignInLinkContent(link, state, denial, exchange = {
        if (forCopy) model.acceptCustodyEmailSignIn(link)
        else {
            var completed = false
            model.completeEmailSignIn(link) { completed = true }.join()
            completed
        }
    }, close = close)
}

@Composable
internal fun EmailSignInLinkContent(
    link: EmailSignInLink, state: AppState, denial: String?,
    exchange: suspend () -> Boolean, close: () -> Unit,
) {
    var failed by remember(link) { mutableStateOf(false) }
    var exchanging by remember(link) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    suspend fun attempt() {
        exchanging = true
        failed = false
        try {
            if (exchange()) close() else failed = true
        } finally { exchanging = false }
    }
    LaunchedEffect(link) { if (denial == null) attempt() }
    AlertDialog(onDismissRequest = { if (!state.busy) close() },
        title = { Text(localized("Sign in")) },
        text = { Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(java.net.URI(link.origin).host)
            Text(localized("This link works only on the device that requested it. Otherwise, return there and paste the link, or request a fresh sign-in on this device."))
            denial?.let { Text(it) }
            if (exchanging) CircularProgressIndicator(Modifier.size(24.dp))
            state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        } },
        confirmButton = {
            if (failed && denial == null) TextButton(onClick = { scope.launch { attempt() } },
                enabled = !state.busy && !exchanging) { Text(localized("Retry")) }
        },
        dismissButton = { TextButton(onClick = close, enabled = !state.busy && !exchanging) { Text(localized("Cancel")) } })
}

@Composable
internal fun CreateBasstokDialog(state: AppState, model: BasstokViewModel, close: () -> Unit) {
    AlertDialog(onDismissRequest = { if (!state.busy) close() }, confirmButton = {},
        dismissButton = { TextButton(onClick = close, enabled = !state.busy) { Text(localized("Cancel")) } },
        text = { Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            AuthenticationForm(state, model, create = true, done = close)
        } })
}


@Composable
internal fun RecoveryEmailFields(state: AppState, model: BasstokViewModel, activateManager: Boolean = false) {
    var email by remember { mutableStateOf("") }
    val keyboard = androidx.compose.ui.platform.LocalSoftwareKeyboardController.current
    val safety = state.accountSafety
    val context = LocalContext.current
    if (!activateManager) {
        Text(localized("Account security"), style = MaterialTheme.typography.titleMedium)
    }
    val needsVerification = safety?.recoveryEmailVerifiedAt == null ||
        (email.isNotBlank() && !email.trim().equals(safety.recoveryEmail, ignoreCase = true))
    if (activateManager) Text(localized("Recovery email"), style = MaterialTheme.typography.titleMedium)
    Text(if (safety?.recoveryEmailVerifiedAt != null) localized("Verified: {0}", safety.recoveryEmail)
        else localized("Add an email so you can get back in on another device."))
    OutlinedTextField(email, { email = it.take(254) }, label = { Text(localized("Email address")) }, singleLine = true,
        keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(
            keyboardType = androidx.compose.ui.text.input.KeyboardType.Email,
            imeAction = androidx.compose.ui.text.input.ImeAction.Done),
        keyboardActions = androidx.compose.foundation.text.KeyboardActions(onDone = { keyboard?.hide() }))
    Button(onClick = { model.verifyRecoveryEmail(email, activateManager) }, enabled = !state.accountSecurity.busy && email.isNotBlank() && (needsVerification || (activateManager && safety?.pendingInitialFounder == true))) {
        Text(localized(if (activateManager) "Send verification email" else if (safety?.recoveryEmailVerifiedAt != null) "Change email" else "Save with email"))
    }
    if (needsVerification || (activateManager && safety?.pendingInitialFounder == true)) {
        Text(localized("Verify the address from your email, then return here. Opening the email does not sign in that browser."))
        TextButton(onClick = { model.refreshAccountSafety() }, enabled = !state.accountSecurity.busy) { Text(localized("I’ve verified my email")) }
    }
    if (state.accountSecurity.busy) CircularProgressIndicator(Modifier.size(24.dp))
    state.accountSecurity.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
    state.accountSecurity.notice?.let { Text(it) }
    if (!activateManager) {
        OutlinedButton(onClick = { model.addPasskey(context) }, enabled = !state.accountSecurity.busy && Build.VERSION.SDK_INT >= 28) { Text(localized("Save with device")) }
        Text(localized("Or save a passkey using your device’s unlock method."), style = MaterialTheme.typography.bodySmall)
        if (safety != null && !safety.saved) Text(localized("Without an email or passkey, you could lose access if you sign out, lose this device, or remove the app. Basstok cannot restore access for you."), style = MaterialTheme.typography.bodySmall)
        Text(localized("Account link"), style = MaterialTheme.typography.titleSmall)
        androidx.compose.foundation.text.selection.SelectionContainer {
            Text(state.serverUrl + "/account")
        }
        Text(localized("Keep this link to open your Account on another device."), style = MaterialTheme.typography.bodySmall)
    }
}

@Composable
internal fun FounderActivationDialog(state: AppState, model: BasstokViewModel) {
    val requested by model.founderActivationRequested.collectAsState()
    if (!requested) return
    AlertDialog(onDismissRequest = { model.finishFounderActivation(false) },
        title = { Text(localized("Add a recovery email to manage this community")) },
        text = { Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            RecoveryEmailFields(state, model, activateManager = true)
            if (state.accountSafety?.pendingInitialFounder == false) Text(localized("Verified. Your change is ready to retry."))
        } },
        confirmButton = { TextButton(onClick = { model.finishFounderActivation(true) },
            enabled = state.signedIn && state.accountSafety?.pendingInitialFounder == false && !state.accountSecurity.busy) { Text(localized("Retry change")) } },
        dismissButton = { TextButton(onClick = { model.finishFounderActivation(false) }) { Text(localized("Cancel")) } })
}

@Composable
internal fun RecoveryLinkDialog(link: RecoveryLink, state: AppState, model: BasstokViewModel, close: () -> Unit) {
    var replaced by remember(link) { mutableStateOf(false) }
    val context = LocalContext.current
    AlertDialog(onDismissRequest = { if (!state.busy) close() },
        title = { Text(localized(if (replaced) "Your new passkey is ready" else "Recover your account")) },
        text = { Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(link.hostname, style = MaterialTheme.typography.titleMedium)
            Text(localized(if (replaced) "Sign in with your new passkey to continue." else "Create a replacement passkey for this Account. This replaces your old passkeys and signs you out on all devices. This email link does not sign you in."))
            if (android.os.Build.VERSION.SDK_INT < 28) Text(localized("Passkeys require Android 9 or later."))
            if (state.busy) CircularProgressIndicator(Modifier.size(24.dp))
            state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        } },
        confirmButton = {
            Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End,
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(onClick = {
                    if (replaced) model.authenticate(context, PasskeyAction.SignIn, authenticationOrigin = link.origin, done = close)
                    else model.replacePasskey(context, link) { replaced = true }
                }, enabled = !state.busy && android.os.Build.VERSION.SDK_INT >= 28,
                    modifier = Modifier.fillMaxWidth().testTag("recovery-link-continue")) {
                    Text(localized(if (replaced) "Sign in with a passkey" else "Create replacement passkey"))
                }
                TextButton(onClick = close, enabled = !state.busy) { Text(localized("Cancel")) }
            }
        })
}
