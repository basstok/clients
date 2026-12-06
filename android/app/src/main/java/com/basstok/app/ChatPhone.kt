package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.basstok.app.model.*
import com.basstok.app.api.ApiFailure
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import java.util.UUID


internal fun smsStatusText(status: String): String = localized(when (status) {
    "received" -> "Received"
    "accepted" -> "Accepted by provider"
    "sent" -> "Sent"
    "delivered" -> "Delivered"
    "failed" -> "Delivery failed"
    else -> "Delivery unconfirmed. This text may have been sent. Check the Chat and Telnyx before sending another text."
})

internal fun smsReceiveText(status: String): String = localized(when (status) {
    "not_connected" -> "No phone number connected."
    "needs_setup" -> "Receiving needs Telnyx webhook setup."
    "awaiting_test" -> "The webhook is configured. Send a test text to this number to confirm receiving."
    "ready" -> "Ready to receive texts."
    else -> "Text receiving is unavailable."
})

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChatPhoneSheet(chatId: String, model: BasstokViewModel, dismiss: () -> Unit) {
    val appState by model.state.collectAsStateWithLifecycle()
    val sessionEpoch by model.sessionEpoch.collectAsStateWithLifecycle()
    val uri = LocalUriHandler.current
    val fence = remember(chatId) { model.presentationAuthorityFence() }
    var active by remember { mutableStateOf(true) }
    var phone by remember { mutableStateOf<ChatPhone?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var setup by remember { mutableStateOf(false) }
    var number by remember { mutableStateOf("") }
    val apiKey = remember { TextFieldState() }
    var publicKey by remember { mutableStateOf("") }
    var consent by remember { mutableStateOf(false) }
    var recipient by remember { mutableStateOf("") }
    var body by remember { mutableStateOf("") }
    val sendId = remember { UUID.randomUUID().toString() }
    var attempted by remember { mutableStateOf(false) }
    var result by remember { mutableStateOf<String?>(null) }
    var confirmation by remember { mutableStateOf<PhoneSetupConfirmation?>(null) }
    var details by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    fun clearCredentials() { apiKey.edit { replace(0, length, "") }; publicKey = ""; number = ""; consent = false; setup = false }
    fun admitted(): Boolean {
        val current = model.state.value
        return active && fence == model.presentationAuthorityFence() && current.signedIn &&
            current.selectedChat?.id == chatId && current.selectedChat.participants.any { it.id == current.memberId }
    }
    fun clearPresentation() {
        active = false
        phone = null; confirmation = null; recipient = ""; body = ""
        result = null; error = null; details = false; busy = false
        clearCredentials()
    }
    fun close() { clearPresentation(); dismiss() }
    suspend fun load(action: ChatPhoneAction) {
        if (!admitted()) return
        busy = true
        error = null
        confirmation = null
        phone = null
        try {
            val value = model.chatPhone(chatId, action)
            currentCoroutineContext().ensureActive()
            if (!admitted()) throw CancellationException()
            phone = value
            if (!value.canManage) clearCredentials()
        }
        catch (cancelled: CancellationException) { clearPresentation(); throw cancelled }
        catch (_: Exception) {
            if (!admitted()) { close(); throw CancellationException() }
            phone = null
            clearCredentials()
            error = localized("Couldn’t update phone status. Refresh status before making changes.")
        } finally { busy = false }
    }
    fun perform(action: ChatPhoneAction) {
        if (busy || !admitted()) return
        busy = true
        scope.launch { load(action) }
    }
    LaunchedEffect(chatId) { load(ChatPhoneAction.Load) }
    DisposableEffect(chatId) { onDispose { clearPresentation() } }
    val selected = appState.selectedChat
    val participant = appState.signedIn && selected?.id == chatId && selected.participants.any { it.id == appState.memberId }
    val presentationOpen = active && participant && fence.sessionGeneration == sessionEpoch && fence == model.presentationAuthorityFence()
    LaunchedEffect(presentationOpen) { if (!presentationOpen) close() }
    if (!presentationOpen) return
    confirmation?.takeIf { it.accepts(phone, selected?.id, participant, model.presentationAuthorityFence()) }?.let { pending ->
        AlertDialog(onDismissRequest = { confirmation = null },
            text = { Text(localized("Move incoming texts to this Chat? This replaces the current receiving integration, including backup delivery.")) },
            confirmButton = {
                TextButton(onClick = {
                    if (!busy && admitted() && pending.accepts(phone, chatId, true, model.presentationAuthorityFence()))
                        perform(ChatPhoneAction.Configure(pending.connectionId))
                    confirmation = null
                }, enabled = !busy) { Text(localized("Move incoming texts")) }
            },
            dismissButton = { TextButton(onClick = { confirmation = null }) { Text(localized("Cancel")) } })
    }
    ModalBottomSheet(onDismissRequest = ::close) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).imePadding().padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(localized("Text messages"), style = MaterialTheme.typography.titleLarge)
            if (busy) CircularProgressIndicator()
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            TextButton(onClick = { perform(ChatPhoneAction.Load) }, enabled = !busy) { Text(localized("Refresh status")) }
            phone?.let { current ->
                current.number?.let { Text(it) }
                Text(smsReceiveText(current.receiveState))
                current.setup?.let { receiving ->
                    when (receiving.state) {
                        PhoneSetupState.available -> Button(onClick = {
                            if (admitted() && current.canConfigureReceiving(receiving.connectionId))
                                confirmation = PhoneSetupConfirmation(chatId, receiving.connectionId, fence)
                        }, enabled = !busy && participant) { Text(localized("Configure receiving")) }
                        PhoneSetupState.shared_profile -> Text(localized("This text setup is shared with other numbers. Create a separate messaging profile for this number in Telnyx."))
                        PhoneSetupState.provider_action -> Text(localized("Finish activating this number and its messaging profile in Telnyx."))
                        PhoneSetupState.unavailable -> Text(localized("Receiving setup could not be checked. Try again."))
                        PhoneSetupState.configured -> Unit
                    }
                    TextButton(onClick = { uri.openUri("https://portal.telnyx.com/") }) { Text(localized("Open Telnyx")) }
                }
                if (current.canManage && current.webhookUrl != null) {
                    TextButton(onClick = { details = !details }) { Text(localized("Details")) }
                    if (details) SelectionContainer { Text(current.webhookUrl) }
                }
                if (!current.canSend) Text(localized("Text sending is unavailable."))
                if (current.canSend) {
                    Text(localized("Telnyx reports sending enabled. This does not confirm delivery; check each text’s status."))
                    OutlinedTextField(recipient, { recipient = it }, label = { Text(localized("To")) },
                        enabled = !busy && !attempted, singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone))
                    OutlinedTextField(body, { body = it }, label = { Text(localized("Text message")) },
                        enabled = !busy && !attempted, minLines = 3, maxLines = 8)
                    Button(onClick = {
                        if (!busy && !attempted && admitted()) {
                            val submittedRecipient = recipient
                            val submittedBody = body
                            attempted = true
                            busy = true
                            scope.launch {
                                try {
                                    if (!admitted()) { close(); throw CancellationException() }
                                    val message = model.sendSms(chatId, sendId, submittedRecipient, submittedBody)
                                    currentCoroutineContext().ensureActive()
                                    if (!admitted()) { close(); throw CancellationException() }
                                    result = smsStatusText(message.sms?.status ?: "unconfirmed")
                                } catch (cancelled: CancellationException) { clearPresentation(); throw cancelled }
                                catch (failure: Exception) {
                                    if (!admitted()) { close(); throw CancellationException() }
                                    if (failure is ApiFailure && failure.status in setOf(401, 403, 404)) {
                                        phone = null
                                        confirmation = null
                                        clearCredentials()
                                        result = localized("Text sending is unavailable.")
                                    } else result = smsStatusText("unconfirmed")
                                }
                                finally { busy = false }
                            }
                        }
                    }, enabled = !busy && !attempted && recipient.isNotBlank() && body.isNotBlank()) {
                        Text(localized("Send text"))
                    }
                }
                if (current.canManage) {
                    TextButton(onClick = { setup = !setup }, enabled = !busy) { Text(localized("Connect a phone number")) }
                    if (setup) {
                        Text(localized("Use a number in your own Telnyx account. You pay Telnyx directly; Basstok does not purchase numbers. All Chat participants can send texts using this account and see texts admitted during their participation."))
                        OutlinedTextField(number, { number = it }, label = { Text(localized("Phone number")) }, enabled = !busy,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone), singleLine = true)
                        OutlinedSecureTextField(state = apiKey, label = { Text(localized("Telnyx API key")) }, enabled = !busy,
                            textObfuscationMode = TextObfuscationMode.Hidden)
                        OutlinedTextField(publicKey, { publicKey = it }, label = { Text(localized("Telnyx public key")) }, enabled = !busy,
                            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false), singleLine = true)
                        Row {
                            Checkbox(consent, { consent = it }, enabled = !busy)
                            Text(localized("I authorize Chat participants to use my Telnyx account for texts and charges."))
                        }
                        Button(onClick = {
                            val action = ChatPhoneAction.Connect(number, apiKey.text.toString(), publicKey)
                            apiKey.edit { replace(0, length, "") }
                            publicKey = ""
                            perform(action)
                        }, enabled = !busy && consent && number.isNotBlank() && apiKey.text.isNotBlank() && publicKey.isNotBlank()) {
                            Text(localized("Connect phone number"))
                        }
                    }
                    if (current.number != null) TextButton(onClick = { perform(ChatPhoneAction.Remove) }, enabled = !busy) {
                        Text(localized("Disconnect phone number"))
                    }
                }
            }
            result?.let { Text(it) }
            TextButton(onClick = ::close) { Text(localized("Done")) }
        }
    }
}
