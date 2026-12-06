package com.basstok.app

import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private enum class EntryDestination { OtherSignIn, JoinCommunity }

// Keep the active verification workspace through Activity recreation. Phone
// control proofs and unsent digits are never included in saved instance state.
internal class PersonalPhoneEntryDraft {
    var number by mutableStateOf("")
    var code by mutableStateOf("")
    var proof by mutableStateOf<PhoneRecoveryProof?>(null)
    var matched by mutableStateOf<PhoneRecoveryAccount?>(null)
    var verified by mutableStateOf(false)
    var reviewingTerms by mutableStateOf(false)
    var working by mutableStateOf(false)
    var error by mutableStateOf<String?>(null)
    var nextSendAt by mutableLongStateOf(0L)

    fun clear() {
        number = ""
        code = ""
        proof = null
        matched = null
        verified = false
        reviewingTerms = false
        working = false
        error = null
        nextSendAt = 0L
    }
}



@Composable
internal fun NativeAccountEntry(
    state: AppState, model: BasstokViewModel, invitation: AccountInvitation? = null,
    openCommunity: (String) -> Unit = {},
) {
    val draft = model.personalPhoneEntry
    LaunchedEffect(draft.nextSendAt) {
        if (draft.nextSendAt > 0) {
            delay((draft.nextSendAt - SystemClock.elapsedRealtime()).coerceAtLeast(0))
            draft.nextSendAt = 0
        }
    }
    var destination by remember(invitation?.origin, invitation?.token) {
        mutableStateOf<EntryDestination?>(if (invitation != null) EntryDestination.JoinCommunity else null)
    }
    val normalized = personalPhoneNumber(draft.number)
    val reviewingTerms = draft.reviewingTerms && state.signedIn && state.accountSafety?.termsAccepted == false
    val ready = !draft.working && !state.busy && !state.refreshing
    val verificationUnavailable = stringResource(R.string.android_account_phone_unavailable)
    val genericError = stringResource(R.string.android_account_continue_error)

    fun run(action: suspend () -> Unit) {
        if (!ready || draft.working) return
        draft.working = true
        draft.error = null
        model.viewModelScope.launch {
            try { action() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                val rejection = failure as? com.basstok.app.api.ApiFailure
                if (rejection?.status == 429 && rejection.code == "phone_verification_limited") {
                    rejection.retryAfterSeconds?.let { draft.nextSendAt = SystemClock.elapsedRealtime() + it * 1_000 }
                }
                draft.error = when (rejection?.code) {
                    "phone_device_unsupported", "phone_device_unavailable" -> verificationUnavailable
                    else -> rejection?.message ?: genericError
                }
            } finally { draft.working = false }
        }
    }
    fun submitCode(activeProof: PhoneRecoveryProof, value: String) = run {
        draft.matched = model.verifyPersonalPhoneCode(activeProof, value)
        draft.verified = true
        draft.code = ""
        model.finishPersonalPhoneEntry(activeProof, draft.matched).join()
    }
    fun sendCode() {
        if (draft.nextSendAt != 0L) return
        run {
            val accepted = model.requestPersonalPhoneCode(checkNotNull(normalized))
            draft.proof = accepted
            draft.code = ""
        }
    }
    fun continueEntry() {
        val activeProof = draft.proof
        when {
            reviewingTerms -> if (ready) state.accountSafety?.requiredTermsVersion?.let { model.acceptTerms(it) }
            activeProof == null && normalized != null -> sendCode()
            activeProof != null && draft.verified -> run { model.finishPersonalPhoneEntry(activeProof, draft.matched).join() }
            activeProof != null && draft.code.length in 5..6 -> submitCode(activeProof, draft.code)
        }
    }

    val workspace = destination
    if (workspace != null && !reviewingTerms) {
        AccountAddressEntry(workspace, state, model, invitation.takeIf { workspace == EntryDestination.JoinCommunity },
            back = { destination = null }, openCommunity = openCommunity)
        return
    }

    AccountWorkspace {
        Text("Basstok", style = MaterialTheme.typography.headlineLarge)
        Text(stringResource(R.string.android_account_verify_title), style = MaterialTheme.typography.headlineSmall)
        OutlinedTextField(value = draft.number, onValueChange = { draft.number = it.take(64); draft.error = null },
            label = { Text(stringResource(R.string.android_account_phone_number)) },
            placeholder = { Text("+1 202 555 0100") }, singleLine = true,
            readOnly = reviewingTerms || draft.proof != null || draft.working || state.busy,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone, imeAction = ImeAction.Done),
            keyboardActions = KeyboardActions(onDone = { continueEntry() }),
            modifier = Modifier.fillMaxWidth().testTag("personal-phone-number"))
        if (reviewingTerms) {
            val links = LocalUriHandler.current
            Text(stringResource(R.string.android_account_terms_intro))
            TextButton(onClick = { links.openUri(BuildConfig.TERMS_URL) }) { Text(localized("Terms of use")) }
            TextButton(onClick = { links.openUri(BuildConfig.PRIVACY_URL) }) { Text(localized("Privacy policy")) }
        } else if (draft.proof == null) {
            Text(stringResource(R.string.android_account_phone_disclosure), style = MaterialTheme.typography.bodyMedium)
        } else if (!draft.verified) {
            OutlinedTextField(draft.code, { value ->
                if (draft.working) return@OutlinedTextField
                draft.error = null
                val digits = value.filter { it in '0'..'9' }.take(6)
                draft.code = digits
                if (digits.length == 6) draft.proof?.let { submitCode(it, digits) }
            }, label = { Text(stringResource(R.string.android_account_security_code)) }, singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { continueEntry() }),
                modifier = Modifier.fillMaxWidth().semantics { contentType = ContentType.SmsOtpCode }
                    .testTag("personal-phone-code"))
        }
        Button(onClick = ::continueEntry,
            enabled = ready && (reviewingTerms || normalized != null && draft.proof == null &&
                draft.nextSendAt == 0L || draft.verified || draft.code.length in 5..6),
            modifier = Modifier.fillMaxWidth().testTag(if (reviewingTerms) "account-accept-terms" else "personal-phone-continue")) {
            Text(stringResource(when {
                reviewingTerms -> R.string.android_account_agree_continue
                draft.proof == null -> R.string.android_account_verify
                else -> R.string.android_account_continue
            }))
        }
        if (draft.proof != null && !draft.verified) {
            TextButton(onClick = ::sendCode, enabled = ready && draft.nextSendAt == 0L) {
                Text(stringResource(R.string.android_account_send_new_code))
            }
            TextButton(onClick = { draft.proof = null; draft.code = ""; draft.error = null }, enabled = ready) {
                Text(stringResource(R.string.android_account_change_phone))
            }
        }
        (draft.error ?: state.error)?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        state.notice?.let { Text(it) }
        if (!reviewingTerms && draft.proof == null) {
            OutlinedButton(onClick = { destination = EntryDestination.OtherSignIn }, enabled = ready, modifier = Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.android_account_other_sign_in))
            }
            OutlinedButton(onClick = { destination = EntryDestination.JoinCommunity }, enabled = ready, modifier = Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.android_account_join_community))
            }
        }
    }
}

@Composable
private fun AccountAddressEntry(
    destination: EntryDestination, state: AppState, model: BasstokViewModel, invitation: AccountInvitation?,
    back: () -> Unit, openCommunity: (String) -> Unit,
) {
    var address by remember(invitation?.origin, invitation?.token) { mutableStateOf(invitation?.origin.orEmpty()) }
    var selectedInvitation by remember(invitation?.origin, invitation?.token) { mutableStateOf(invitation) }
    var selectedOrigin by remember(invitation?.origin, invitation?.token) { mutableStateOf<String?>(null) }
    val recent by model.recentBasstoks.collectAsState()
    val community = destination == EntryDestination.JoinCommunity
    val working = state.busy || state.refreshing
    fun lookup(input: String) {
        selectedInvitation = if (community) AccountInvitation.parse(input.trim()) ?: invitation?.takeIf { it.origin == input } else null
        val requested = selectedInvitation?.origin ?: input.trim()
        if (requested == BasstokHostingOrigin || requested == "basstok.com") return
        model.connect(requested) { admitted ->
            val current = model.state.value
            selectedOrigin = current.serverUrl
            if (community && admitted) openCommunity(current.serverUrl)
        }
    }
    // Discovery only. The invitation is submitted by the explicit Join action.
    LaunchedEffect(invitation?.origin, invitation?.token) { invitation?.let { lookup(it.origin) } }
    BackHandler(enabled = !working, onBack = back)
    AccountWorkspace {
        TextButton(onClick = back, enabled = !working) { Text(localized("Back")) }
        Text(stringResource(if (community) R.string.android_account_join_community else R.string.android_account_other_sign_in),
            style = MaterialTheme.typography.headlineSmall)
        if (selectedOrigin != null && selectedOrigin == state.serverUrl && state.connected && !state.signedIn) {
            Text(java.net.URI(state.serverUrl).host ?: state.serverUrl)
            key(state.serverUrl) {
                AuthenticationForm(state, model, invitation = selectedInvitation, allowJoin = community, done = { if (community) openCommunity(state.serverUrl) })
            }
        } else {
            OutlinedTextField(address, { address = it.take(2048) }, singleLine = true,
                label = { Text(stringResource(R.string.android_account_address)) }, modifier = Modifier.fillMaxWidth())
            Button(onClick = { lookup(address) }, enabled = address.isNotBlank() && !working,
                modifier = Modifier.fillMaxWidth()) { Text(stringResource(R.string.android_account_continue)) }
            recent.filter { it != BasstokHostingOrigin }.forEach { origin ->
                TextButton(onClick = { lookup(origin) }, enabled = !working) { Text(java.net.URI(origin).host ?: origin) }
            }
            state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        }
    }
}

@Composable
internal fun AccountWorkspace(content: @Composable ColumnScope.() -> Unit) {
    Surface(Modifier.fillMaxSize()) {
        Box(Modifier.fillMaxSize().safeDrawingPadding().imePadding(), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 520.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp), content = content)
        }
    }
}
