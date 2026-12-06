package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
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


internal fun sipStatusText(status: String): String = localized(when (status) {
    "received" -> "Received"
    "accepted" -> "Accepted by provider"
    "failed" -> "Delivery failed"
    else -> "Delivery unconfirmed. This text may have been sent. Retry checks the same submission; it does not send a new text."
})

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChatSipText(chatId: String, model: BasstokViewModel, initialRecipient: String = "", dismiss: () -> Unit) {
    var recipient by remember(chatId) { mutableStateOf(initialRecipient) }
    var text by remember(chatId) { mutableStateOf("") }
    var calling by remember { mutableStateOf<ChatCalling?>(null) }
    var checking by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf(false) }
    var needsConnection by remember { mutableStateOf(false) }
    var setup by remember { mutableStateOf(false) }
    var active by remember { mutableStateOf(true) }
    val fence = remember { model.presentationAuthorityFence() }
    val scope = rememberCoroutineScope()
    val current by model.state.collectAsStateWithLifecycle()
    val epoch by model.sessionEpoch.collectAsStateWithLifecycle()
    fun authorized(): Boolean {
        val state = model.state.value
        return active && fence == model.presentationAuthorityFence() && state.signedIn &&
            state.selectedChat?.id == chatId && state.selectedChat.participants.any { it.id == state.memberId }
    }
    fun close() { active = false; recipient = ""; text = ""; calling = null; setup = false; dismiss() }
    fun refresh() {
        if (checking || !authorized()) return
        checking = true
        failure = false
        scope.launch {
            try {
                val value = model.chatCalling(chatId, ChatCallingAction.Load)
                currentCoroutineContext().ensureActive()
                if (authorized()) calling = value
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { if (authorized()) { calling = null; failure = true } }
            finally { checking = false }
        }
    }
    LaunchedEffect(chatId) { refresh() }
    LaunchedEffect(current.signedIn, current.selectedChat?.id, current.selectedChat?.participants, epoch) {
        if (!authorized()) close()
    }
    DisposableEffect(chatId) { onDispose { active = false; recipient = ""; text = ""; calling = null } }
    ModalBottomSheet(onDismissRequest = ::close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).imePadding().padding(24.dp)
            .testTag("calling-text-form"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(localized("Text using calling account"), style = MaterialTheme.typography.titleLarge)
            OutlinedTextField(recipient, { recipient = it }, label = { Text(localized("Phone number or account address")) },
                singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii),
                modifier = Modifier.fillMaxWidth().testTag("calling-text-recipient"))
            OutlinedTextField(text, { text = it }, label = { Text(localized("Text message")) },
                minLines = 3, maxLines = 8, modifier = Modifier.fillMaxWidth().testTag("calling-text-body"))
            if (text.toByteArray(Charsets.UTF_8).size > 1024) Text(localized("Text is too long. Shorten it before sending."))
            Button(onClick = {
                if (authorized() && !checking) {
                    if (calling?.sipMessageAvailable != true) { needsConnection = true; refresh() }
                    else if (model.sendSipText(chatId, recipient, text)) close()
                }
            }, enabled = authorized() && !checking && validSipRecipient(recipient) && validSipText(text),
                modifier = Modifier.testTag("calling-text-send")) {
                Text(localized("Send text"))
            }
            if (checking) CircularProgressIndicator()
            if (failure) Text(localized("Couldn’t update phone status. Refresh status before making changes."), color = MaterialTheme.colorScheme.error)
            current.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            Text(localized("Your calling provider must support texts. Charges may apply. This is separate from cellular SMS."),
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            if (needsConnection) {
                if (calling?.sipMessageAvailable == true) {
                    Text(localized("Ready to send. Review your text, then choose Send text."))
                } else {
                    Text(localized("Connect to send"), style = MaterialTheme.typography.titleMedium)
                    Text(localized("Your text stays here while you connect a calling account that supports messages."))
                    if (calling?.connection != null) Text(localized("Text sending is unavailable."))
                    TextButton(onClick = { setup = true }, enabled = !checking,
                        modifier = Modifier.testTag("calling-text-connect")) { Text(localized("Phone settings")) }
                    TextButton(onClick = ::refresh, enabled = !checking) { Text(localized("Check connection")) }
                }
            }
            TextButton(onClick = ::close, modifier = Modifier.testTag("calling-text-done")) { Text(localized("Done")) }
        }
    }
    if (setup) ChatCallingSheet(chatId, model, setupOnly = true) { setup = false; refresh() }
}
