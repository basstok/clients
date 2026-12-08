package com.basstok.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.basstok.app.secure.OmemoMaxBody
import com.basstok.app.secure.XmppAccessUnavailable
import com.basstok.app.secure.XmppChatLine
import com.basstok.app.secure.XmppChatOpening
import com.basstok.app.secure.XmppChatPage
import com.basstok.app.secure.XmppChatSelection
import com.basstok.app.secure.XmppCredentialSetupUnconfirmed
import com.basstok.app.secure.XmppDeviceUnavailable
import com.basstok.app.secure.XmppEarlierDevicePending
import com.basstok.app.secure.XmppHistoryOutcome
import com.basstok.app.secure.XmppIdentityChanged
import com.basstok.app.secure.XmppInstallationChanged
import com.basstok.app.secure.XmppSendResult
import com.basstok.app.secure.XmppTrustLevel
import com.basstok.app.secure.XmppTrustPresentation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SecureMessageDetail(selection: XmppChatSelection, back: (() -> Unit)?) {
    var page by remember(selection) { mutableStateOf<XmppChatPage?>(null) }
    var trust by remember(selection) { mutableStateOf<XmppTrustPresentation?>(null) }
    var waitingForDevice by remember(selection) { mutableStateOf(false) }
    var pending by remember(selection) { mutableStateOf(false) }
    var draft by remember(selection) { mutableStateOf("") }
    var checkedFingerprint by remember(selection) { mutableStateOf("") }
    var busy by remember(selection) { mutableStateOf(true) }
    var feedback by remember(selection) { mutableStateOf<Int?>(null) }
    var canRetrySetup by remember(selection) { mutableStateOf(false) }
    var previousInstallation by remember(selection) { mutableStateOf<XmppInstallationChanged?>(null) }
    var confirmReplacement by remember(selection) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val list = rememberLazyListState()
    val chat = selection.chat

    fun showComparison(value: XmppTrustPresentation?) {
        checkedFingerprint = ""
        trust = value
    }

    fun showPage(value: XmppChatPage) {
        showComparison(null)
        waitingForDevice = false
        page = value
        pending = value.pending
    }

    suspend fun read(retrySetup: Boolean = false, catchUp: Boolean = false,
                     replacement: XmppInstallationChanged? = null) {
        val previous = page
        val after = previous?.takeIf { catchUp && it.canCatchUp }?.lastArchiveId
        when (val result = chat.open(retrySetup, after, replacement)) {
            is XmppChatOpening.Ready -> {
                val loaded = if (previous != null && after != null && result.page.canCatchUp) result.page.copy(
                    items = (previous.items + result.page.items).groupBy(XmppChatLine::id).values.map {
                        it.lastOrNull { line -> line.text != null } ?: it.last()
                    }.takeLast(128),
                    before = previous.before,
                ) else result.page
                showPage(loaded)
            }
            is XmppChatOpening.AwaitDevice -> {
                page = null
                showComparison(result.trust)
                waitingForDevice = true
            }
            is XmppChatOpening.ReviewChangedDevice -> {
                page = null
                showComparison(result.trust)
                waitingForDevice = false
            }
        }
    }

    suspend fun perform(action: suspend () -> Unit) {
        busy = true
        feedback = null
        canRetrySetup = false
        previousInstallation = null
        confirmReplacement = false
        try { action() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (failure !is XmppEarlierDevicePending) {
                page = null
                trust = null
            }
            checkedFingerprint = ""
            feedback = when (failure) {
                is XmppIdentityChanged -> R.string.secure_chat_device_changed
                is XmppDeviceUnavailable -> R.string.secure_chat_device_unavailable
                is XmppInstallationChanged -> {
                    previousInstallation = failure
                    R.string.secure_chat_previous_installation
                }
                is XmppEarlierDevicePending -> R.string.secure_chat_previous_device_pending
                is XmppAccessUnavailable -> R.string.secure_chat_access_unavailable
                is XmppCredentialSetupUnconfirmed -> {
                    canRetrySetup = !failure.hasUnreviewedLogins
                    if (failure.hasUnreviewedLogins) R.string.secure_chat_review_login
                    else R.string.secure_chat_retry_setup_description
                }
                else -> R.string.secure_chat_unavailable
            }
        } finally { busy = false }
    }

    fun submit(text: String?) {
        if (busy) return
        val device = page?.deviceBinding
        busy = true
        scope.launch {
            perform {
                val result = chat.send(text, device)
                if (text != null && result != XmppSendResult.EarlierSubmissionAwaitingReceipt) draft = ""
                pending = result != XmppSendResult.Accepted
                if (!pending) read(catchUp = true)
                else if (page?.trustLevel == XmppTrustLevel.FirstUse) {
                    val visible = checkNotNull(page)
                    page = visible.copy(pending = true, trustLevel = XmppTrustLevel.Remembered)
                }
            }
        }
    }

    LaunchedEffect(selection) {
        val prepare = selection.prepareHistory
        // Keep a slow provider from blocking the initial conversation. Finish bounded
        // recovery pages in this foreground conversation and refresh once after import.
        val initial = prepare?.let { withTimeoutOrNull(7_500) { it() ?: XmppHistoryOutcome.Empty } }
        perform { read() }
        if (prepare != null && (initial == null || initial == XmppHistoryOutcome.More)) {
            var recovered: XmppHistoryOutcome?
            do {
                delay(1_000)
                recovered = withTimeoutOrNull(15_000) { prepare() }
            } while (recovered == XmppHistoryOutcome.More)
            if (recovered == XmppHistoryOutcome.Complete) {
                snapshotFlow { busy }.first { !it }
                if (page != null) perform { read() }
            }
        }
    }
    val lines = page?.items.orEmpty()
    LaunchedEffect(selection, lines.lastOrNull()?.id) {
        if (lines.isNotEmpty()) list.scrollToItem(lines.lastIndex + if (page?.before != null) 1 else 0)
    }
    val previous = previousInstallation
    if (confirmReplacement && previous != null) AlertDialog(
        onDismissRequest = { confirmReplacement = false },
        title = { Text(stringResource(R.string.secure_chat_replace_installation)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(stringResource(R.string.secure_chat_replace_installation_explanation))
                Text(previous.fingerprint, fontFamily = FontFamily.Monospace)
            }
        },
        confirmButton = {
            TextButton(onClick = { scope.launch { perform { read(replacement = previous) } } },
                modifier = Modifier.testTag("secure-chat-replace-confirm")) {
                Text(stringResource(R.string.secure_chat_replace_installation))
            }
        },
        dismissButton = { TextButton(onClick = { confirmReplacement = false }) { Text(localized("Cancel")) } },
    )
    Column(Modifier.fillMaxSize().imePadding().testTag("secure-chat")) {
        TopAppBar(
            title = { Text(selection.title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            windowInsets = WindowInsets(0, 0, 0, 0),
            navigationIcon = {
                if (back != null) IconButton(onClick = back) {
                    Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                }
            },
            actions = {
                if (page?.canCompose == true && trust == null) IconButton(
                    onClick = { scope.launch { perform { showComparison(chat.fingerprint()) } } },
                    enabled = !busy,
                    modifier = Modifier.testTag("secure-chat-compare"),
                ) { Icon(painterResource(R.drawable.ms_shield), stringResource(R.string.secure_chat_compare_action)) }
                IconButton(
                    onClick = { scope.launch { perform { read(catchUp = true) } } },
                    enabled = !busy,
                    modifier = Modifier.testTag("secure-chat-refresh"),
                ) {
                    Icon(painterResource(R.drawable.ms_refresh), stringResource(R.string.secure_chat_refresh))
                }
            },
        )
        val status = feedback
        if (status != null) Text(
            stringResource(status), Modifier.padding(16.dp).semantics { liveRegion = LiveRegionMode.Polite },
            color = MaterialTheme.colorScheme.error,
        )
        val identity = trust
        if (identity != null) {
            LazyColumn(Modifier.weight(1f)) {
                item {
                    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        val previous = identity.previousFingerprint
                        Text(stringResource(if (previous == null) R.string.secure_chat_verify
                            else R.string.secure_chat_changed_title), style = MaterialTheme.typography.titleMedium)
                        if (previous != null) {
                            Text(stringResource(R.string.secure_chat_previous_fingerprint))
                            Text(previous, fontFamily = FontFamily.Monospace)
                        }
                        Text(stringResource(R.string.secure_chat_own_fingerprint))
                        Text(identity.localFingerprint, Modifier.testTag("secure-chat-own-fingerprint"),
                            fontFamily = FontFamily.Monospace)
                        if (!waitingForDevice && identity.peerFingerprint != null) {
                            Text(stringResource(R.string.secure_chat_reported_fingerprint))
                            Text(identity.peerFingerprint, fontFamily = FontFamily.Monospace)
                            Text(stringResource(R.string.secure_chat_compare))
                            OutlinedTextField(
                                value = checkedFingerprint,
                                onValueChange = { if (it.length <= 128) checkedFingerprint = it },
                                enabled = !busy,
                                label = { Text(stringResource(R.string.secure_chat_checked_fingerprint)) },
                                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
                                modifier = Modifier.fillMaxWidth().testTag("secure-chat-peer-fingerprint"),
                            )
                            Button(
                                onClick = {
                                    scope.launch {
                                        perform {
                                            val verified = chat.verify(checkedFingerprint)
                                            if (verified != null) showPage(verified)
                                            else feedback = R.string.secure_chat_wrong_fingerprint
                                        }
                                    }
                                },
                                enabled = !busy && checkedFingerprint.count { !it.isWhitespace() } == 64,
                                modifier = Modifier.testTag("secure-chat-verify"),
                            ) { Text(stringResource(R.string.secure_chat_verify)) }
                            if (previous == null && page != null)
                                TextButton(onClick = { showComparison(null); feedback = null }) {
                                    Text(localized("Done"))
                                }
                        } else Text(stringResource(R.string.secure_chat_waiting))
                    }
                }
            }
        } else if (page != null) {
            val current = checkNotNull(page)
            Row(Modifier.padding(horizontal = 16.dp), horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Icon(painterResource(R.drawable.ms_lock), null)
                val label = if (!current.canCompose) R.string.secure_chat_read_only else when (current.trustLevel) {
                    XmppTrustLevel.FirstUse -> R.string.secure_chat_first_use
                    XmppTrustLevel.Remembered -> R.string.secure_chat_remembered
                    XmppTrustLevel.Verified -> R.string.secure_chat_verified
                }
                Text(stringResource(label), style = MaterialTheme.typography.labelMedium,
                    modifier = Modifier.testTag("secure-chat-trust-status"))
            }
            LazyColumn(Modifier.weight(1f).fillMaxWidth(), state = list, verticalArrangement = Arrangement.Bottom) {
                val marker = page?.before
                if (marker != null) item {
                    TextButton(enabled = !busy, onClick = {
                        scope.launch {
                            perform {
                                val earlier = chat.refresh(marker)
                                page = earlier.copy(
                                    items = (earlier.items + lines).distinctBy(XmppChatLine::id).take(128),
                                    lastArchiveId = current.lastArchiveId, moreForward = current.moreForward,
                                )
                                pending = earlier.pending
                            }
                        }
                    }) { Text(stringResource(R.string.secure_chat_earlier)) }
                }
                items(lines, key = XmppChatLine::id) { line -> EncryptedMessageLine(line) }
                if (current.moreForward || current.deferredIncoming) item {
                    TextButton(enabled = !busy, onClick = { scope.launch { perform { read(catchUp = true) } } }) {
                        Text(stringResource(R.string.secure_chat_newer))
                    }
                }
            }
            if (pending && current.canCompose) {
                Text(stringResource(R.string.secure_chat_pending), Modifier.padding(horizontal = 16.dp),
                    style = MaterialTheme.typography.bodySmall)
                TextButton(onClick = { submit(null) }, enabled = !busy,
                    modifier = Modifier.padding(horizontal = 8.dp).testTag("secure-chat-retry")) {
                    Text(stringResource(R.string.secure_chat_retry))
                }
            }
            if (current.canCompose) Row(Modifier.padding(12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.Bottom) {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { if (it.length <= OmemoMaxBody && it.encodeToByteArray().size <= OmemoMaxBody) draft = it },
                    enabled = !busy,
                    label = { Text(localized("Message")) },
                    maxLines = 4,
                    modifier = Modifier.weight(1f).testTag("secure-chat-body"),
                )
                FilledIconButton(onClick = { submit(draft) }, enabled = !busy && !pending && draft.isNotBlank(),
                    modifier = Modifier.testTag("secure-chat-send")) {
                    Icon(painterResource(R.drawable.ms_send), localized("Send"))
                }
            }
        } else Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
            if (busy) CircularProgressIndicator()
            else if (feedback != null) {
                if (previous != null) TextButton(onClick = { confirmReplacement = true },
                    modifier = Modifier.testTag("secure-chat-replace-installation")) {
                    Text(stringResource(R.string.secure_chat_replace_installation))
                } else if (canRetrySetup) TextButton(onClick = {
                    scope.launch { perform { read(retrySetup = true) } }
                }, modifier = Modifier.testTag("secure-chat-retry-setup")) {
                    Text(stringResource(R.string.secure_chat_retry_setup))
                } else TextButton(onClick = { scope.launch { perform { read() } } }) { Text(localized("Try again")) }
            }
        }
    }
}

@Composable
internal fun EncryptedMessageLine(line: XmppChatLine, sender: String? = null) {
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
        horizontalAlignment = if (line.mine) Alignment.End else Alignment.Start) {
        sender?.let { Text(it, style = MaterialTheme.typography.labelSmall) }
        Surface(
            shape = MaterialTheme.shapes.medium,
            color = if (line.mine) MaterialTheme.colorScheme.primaryContainer
            else MaterialTheme.colorScheme.surfaceContainer,
        ) {
            Text(line.text ?: stringResource(R.string.secure_chat_cannot_read), Modifier.padding(12.dp))
        }
        Text(secureMessageDate(line), style = MaterialTheme.typography.labelSmall)
    }
}
