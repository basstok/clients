package com.basstok.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.Alignment
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.unit.dp
import com.basstok.app.model.*
import com.basstok.app.api.ApiFailure
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun PhoneVerificationScreen(model: BasstokViewModel,
    perform: suspend (AccountPhoneAction) -> MemberPhone = model::accountPhone) {
    var showPlan by remember { mutableStateOf(false) }
    if (showPlan) AccountPlanScreen(model) { showPlan = false }
    Surface(Modifier.fillMaxSize()) {
        Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 560.dp).fillMaxWidth().padding(24.dp).verticalScroll(rememberScrollState())
                .testTag("phone-verification-gate"), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text(localized("Your phone number"), style = MaterialTheme.typography.headlineLarge)
                AccountPhoneFields(perform, required = true)
                TextButton(onClick = { showPlan = true }, modifier = Modifier.testTag("open-plan")) { Text(localized("Plan")) }
                TextButton(onClick = { model.signOut() }) { Text(localized("Remove from this device")) }
            }
        }
    }
}

@Composable
internal fun AccountPhoneFields(
    perform: suspend (AccountPhoneAction) -> MemberPhone, required: Boolean = false, replacing: Boolean = false,
) {
    var status by remember { mutableStateOf<MemberPhone?>(null) }
    var expanded by remember { mutableStateOf(false) }
    var requestExpanded by remember { mutableStateOf(false) }
    var number by remember { mutableStateOf("") }
    var code by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    suspend fun run(action: AccountPhoneAction) {
        busy = true
        error = null
        code = ""
        try {
            status = perform(action)
            number = ""
            requestExpanded = false
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            error = (failure as? ApiFailure)?.message ?: localized("Phone verification is temporarily unavailable.")
        } finally { busy = false }
    }
    fun submit(action: AccountPhoneAction) {
        if (!busy) {
            busy = true
            scope.launch { run(action) }
        }
    }
    LaunchedEffect(Unit) { run(AccountPhoneAction.Load) }
    if (!required && !replacing) TextButton(onClick = { expanded = !expanded; requestExpanded = false; code = ""; number = "" },
        modifier = Modifier.testTag("account-phone")) { Text(localized("Phone verification")) }
    if (required || replacing || expanded) Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (required) Text(localized("Verify your number to start using Basstok."))
        if (busy) CircularProgressIndicator()
        error?.let {
            Column(Modifier.testTag("phone-error-recovery"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.testTag("phone-error"))
                TextButton(onClick = { submit(AccountPhoneAction.Load) }, enabled = !busy) { Text(localized("Refresh status")) }
            }
        }
        status?.let { current ->
            if (!required && !replacing) Text(localized("Your verified number is private. Recovery and Admin access remain separate."))
            if (current.canVerify) {
                Text(localized("SMS delivery may incur your carrier’s usual charges."))
            }
            if (current.canVerify) Text(current.allowedCountries.joinToString(", ") {
                when (it) {
                    "US" -> localized("United States")
                    "PY" -> localized("Paraguay")
                    else -> localized("Germany")
                }
            })
            current.verifiedPhone?.let { verified ->
                Text(verified.phoneNumber, modifier = Modifier.testTag("phone-verified-number"))
                Text(localized("Phone verified"))
                if (!replacing) TextButton(onClick = { submit(AccountPhoneAction.Remove) }, enabled = !busy,
                    modifier = Modifier.testTag("phone-remove")) { Text(localized("Remove phone verification")) }
            }
            if (!current.canVerify) {
                Text(localized(if (current.allowedCountries.isEmpty())
                    "Phone verification is unavailable for this account."
                    else "Phone verification is temporarily unavailable."), modifier = Modifier.testTag("phone-unavailable"))
            } else {
                val imeBottom = WindowInsets.ime.getBottom(LocalDensity.current)
                current.pending?.let { pending ->
                    val verifyFields = remember { BringIntoViewRequester() }
                    var codeFocused by remember { mutableStateOf(false) }
                    LaunchedEffect(codeFocused, code, imeBottom) {
                        if (codeFocused && imeBottom > 0) {
                            withFrameNanos {}
                            verifyFields.bringIntoView()
                        }
                    }
                    Text(pending.phoneNumber, modifier = Modifier.testTag("phone-pending-number"))
                    Text(localized("Enter the six-digit code sent by SMS. It expires after five minutes."))
                    Column(Modifier.testTag("phone-verify-fields").bringIntoViewRequester(verifyFields), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        OutlinedTextField(code, { code = it.take(32) }, label = { Text(localized("Verification code")) },
                            singleLine = true, enabled = !busy,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword, imeAction = ImeAction.Done),
                            keyboardActions = KeyboardActions(onDone = {
                                if (!busy && validPhoneCode(code)) submit(AccountPhoneAction.Complete(pending.verificationId, code))
                            }),
                            modifier = Modifier.testTag("phone-code").onFocusChanged { codeFocused = it.isFocused }
                                .semantics { contentType = ContentType.SmsOtpCode })
                        Button(onClick = { submit(AccountPhoneAction.Complete(pending.verificationId, code)) },
                            enabled = !busy && validPhoneCode(code),
                            modifier = Modifier.testTag("phone-complete")) { Text(localized("Verify phone")) }
                    }
                }
                if (current.pending != null) {
                    TextButton(onClick = { requestExpanded = !requestExpanded; number = "" }, enabled = !busy,
                        modifier = Modifier.testTag("phone-new-code")) {
                        Text(localized(if (requestExpanded) "Cancel" else "Send a new code"))
                    }
                }
                if (current.pending == null || requestExpanded) {
                    val requestFields = remember { BringIntoViewRequester() }
                    var numberFocused by remember { mutableStateOf(false) }
                    LaunchedEffect(numberFocused, number, imeBottom) {
                        if (numberFocused && imeBottom > 0) {
                            withFrameNanos {}
                            requestFields.bringIntoView()
                        }
                    }
                    Text(localized("Use international format, including +1, +595 or +49."))
                    Column(Modifier.bringIntoViewRequester(requestFields), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        OutlinedTextField(number, { number = it.take(64) }, label = { Text(localized("Phone number")) },
                            singleLine = true, enabled = !busy, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone),
                            modifier = Modifier.testTag("phone-number").onFocusChanged { numberFocused = it.isFocused })
                        Button(onClick = { submit(AccountPhoneAction.Request(number)) }, enabled = !busy && current.acceptsNumber(number),
                            modifier = Modifier.testTag("phone-request")) { Text(localized("Send verification code")) }
                    }
                }
            }
        }
        if (!required && !replacing) TextButton(onClick = { expanded = false; requestExpanded = false; code = ""; number = "" }) { Text(localized("Cancel")) }
    }
}
