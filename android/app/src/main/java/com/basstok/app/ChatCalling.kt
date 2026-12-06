package com.basstok.app



import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChatCallingSheet(chatId: String, model: BasstokViewModel, initialNumber: String = "", setupOnly: Boolean = false, dismiss: () -> Unit) {
    val state by model.state.collectAsStateWithLifecycle()
    var calling by remember { mutableStateOf<ChatCalling?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf(false) }
    var setup by remember { mutableStateOf(false) }
    var fax by remember { mutableStateOf(false) }
    var text by remember { mutableStateOf(false) }
    var settings by remember { mutableStateOf(false) }
    var registrar by remember { mutableStateOf("") }
    var username by remember { mutableStateOf("") }
    val password = remember { TextFieldState() }
    var port by remember { mutableStateOf("5061") }
    var realm by remember { mutableStateOf("") }
    var advanced by remember { mutableStateOf(false) }
    var number by remember { mutableStateOf(initialNumber) }
    var active by remember { mutableStateOf(true) }
    val epoch = remember { model.sessionEpoch.value }
    val scope = rememberCoroutineScope()
    fun clearDraft() {
        registrar = ""; username = ""; password.edit { replace(0, length, "") }; port = "5061"; realm = ""
        setup = false; advanced = false
    }
    fun close() { active = false; number = ""; settings = false; clearDraft(); dismiss() }
    suspend fun load(action: ChatCallingAction) {
        busy = true
        error = false
        try {
            val value = model.chatCalling(chatId, action)
            currentCoroutineContext().ensureActive()
            calling = value
            if (!value.canManage) clearDraft()
        } catch (cancelled: CancellationException) { calling = null; clearDraft(); throw cancelled }
        catch (_: Exception) { calling = null; clearDraft(); error = true }
        finally { busy = false }
    }
    fun perform(action: ChatCallingAction) {
        if (busy) return
        busy = true
        scope.launch { load(action) }
    }
    LaunchedEffect(chatId, state.accountSafety?.pendingInitialFounder) { load(ChatCallingAction.Load) }
    DisposableEffect(chatId) { onDispose { active = false; number = ""; clearDraft() } }
    ModalBottomSheet(onDismissRequest = ::close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).imePadding().padding(24.dp)
            .testTag(if (setupOnly) "fax-connection-form" else "phone-settings-form"),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(localized(if (setupOnly) "Phone settings" else "Phone calls"), style = MaterialTheme.typography.titleLarge)
            if (!setupOnly) {
                OutlinedTextField(number, { number = it }, label = { Text(localized("Phone number")) },
                    maxLines = 3, enabled = !busy, modifier = Modifier.fillMaxWidth().testTag("phone-call-number"),
                    supportingText = { Text(localized("Use international format, including +1, +595 or +49.")) },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone))
            }
            if (busy) CircularProgressIndicator()
            if (error) Text(localized("Couldn’t update phone status. Refresh status before making changes."), color = MaterialTheme.colorScheme.error)
            TextButton(onClick = { perform(ChatCallingAction.Load) }, enabled = !busy) { Text(localized("Refresh status")) }
            calling?.let { current ->
                current.connection?.let { Text(localized("Calling account")); Text(it.address) }
                Text(localized(when (current.registration) {
                    CallingRegistration.not_connected -> "No calling account connected."
                    CallingRegistration.unavailable -> "Calling is unavailable. Reconnect your account."
                    CallingRegistration.connecting -> "Connecting to provider…"
                    CallingRegistration.reconnecting -> "Reconnecting…"
                    CallingRegistration.registered -> "Provider connected"
                }))
                if (!setupOnly) {
                    TextButton(onClick = { text = true }, enabled = !busy) { Text(localized("Text using calling account")) }
                    TextButton(onClick = { fax = true }, enabled = !busy) { Text(localized("Send fax")) }
                    TextButton(onClick = { settings = true }, enabled = !busy, modifier = Modifier.testTag("phone-call-settings")) {
                        Text(localized("Phone settings"))
                    }
                }
                if (setupOnly) {
                    current.connection?.let { connection ->
                        HorizontalDivider()
                        Text(localized("Faxes"), style = MaterialTheme.typography.titleMedium)
                        Text(localized("Receive faxes as PDFs in this Chat. Your provider must support fax calls. Charges may apply."))
                        Text(localized("With fax receiving on, incoming calls are answered as faxes instead of ringing your devices. Use a dedicated fax number and calling account."))
                        Text(localized(if (connection.faxReceivingEnabled) "Fax receiving is on." else "Fax receiving is off."))
                        if (!current.faxReceivingSupported) Text(localized("Fax receiving is not available here yet."))
                        else if (connection.faxReceivingEnabled && current.registration != CallingRegistration.registered)
                            Text(localized("Faxes can arrive after your calling account reconnects."))
                        if (current.canManage) TextButton(onClick = {
                            perform(ChatCallingAction.FaxReceiving(connection.connectionId, !connection.faxReceivingEnabled))
                        }, enabled = !busy && (connection.faxReceivingEnabled || current.faxReceivingSupported)) {
                            Text(localized(if (connection.faxReceivingEnabled) "Turn off fax receiving" else "Turn on fax receiving"))
                        }
                    }
                }
                if (setupOnly && !current.canManage && state.accountSafety?.pendingInitialFounder == true) {
                    TextButton(onClick = { model.activatePhoneSetup() }, enabled = !busy) {
                        Text(localized("Enable phone setup"))
                    }
                } else if (setupOnly && !current.canManage && current.connection == null) {
                    Text(localized("An admin can connect a phone for this account."))
                }
                if (setupOnly && current.canManage) {
                    TextButton(onClick = { if (setup) clearDraft() else setup = true }, enabled = !busy) {
                        Text(localized("Connect a calling account"))
                    }
                    if (setup) {
                        OutlinedTextField(registrar, { registrar = it }, label = { Text(localized("Registrar")) },
                            singleLine = true, enabled = !busy, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
                        OutlinedTextField(username, { username = it }, label = { Text(localized("Username")) },
                            singleLine = true, enabled = !busy, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
                        OutlinedSecureTextField(state = password, label = { Text(localized("Password")) },
                            enabled = !busy, textObfuscationMode = TextObfuscationMode.Hidden)
                        TextButton(onClick = { advanced = !advanced }, enabled = !busy) {
                            Text(localized("Advanced connection settings"))
                        }
                        if (advanced) {
                            OutlinedTextField(port, { port = it }, label = { Text(localized("TLS port")) },
                                singleLine = true, enabled = !busy, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number))
                            OutlinedTextField(realm, { realm = it }, label = { Text(localized("Authentication realm")) },
                                singleLine = true, enabled = !busy, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
                            Text(localized("Leave the realm blank unless your provider gives you a different value."))
                        }
                        Text(localized("Your provider may charge for text messages and faxes."))
                        Button(onClick = {
                            val selectedPort = port.toIntOrNull()?.takeIf { it in 1..65535 } ?: return@Button
                            val action = ChatCallingAction.Connect(ChatCallingInput(registrar, username, password.text.toString(), selectedPort, realm))
                            clearDraft()
                            perform(action)
                        }, enabled = !busy && registrar.isNotBlank() && username.isNotBlank() && password.text.isNotEmpty() &&
                            port.toIntOrNull()?.let { it in 1..65535 } == true) {
                            Text(localized("Connect"))
                        }
                    }
                    if (current.connection != null) {
                        TextButton(onClick = { clearDraft(); perform(ChatCallingAction.Reconnect) }, enabled = !busy) { Text(localized("Reconnect")) }
                        TextButton(onClick = { clearDraft(); perform(ChatCallingAction.Remove) }, enabled = !busy) { Text(localized("Disconnect")) }
                    }
                }
            }
            TextButton(onClick = ::close, modifier = Modifier.testTag(if (setupOnly) "fax-connection-done" else "phone-settings-done")) { Text(localized("Done")) }
        }
    }
    if (settings) ChatCallingSheet(chatId, model, setupOnly = true) {
        settings = false
        if (active && model.sessionEpoch.value == epoch) perform(ChatCallingAction.Load)
    }
    if (fax) ChatFaxSend(chatId, model, initialRecipient = number, requiresCustomerLine = calling?.connection != null) { fax = false }
    if (text) ChatSipText(chatId, model, initialRecipient = number) {
        text = false
        if (active && model.sessionEpoch.value == epoch) perform(ChatCallingAction.Load)
    }
}
