package com.basstok.app

import android.content.ClipData
import android.content.ClipboardManager
import android.content.ClipDescription
import android.os.Build
import android.os.PersistableBundle
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ListItem
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.compose.LifecycleResumeEffect
import com.basstok.app.api.MaximumXmppAppPasswords
import com.basstok.app.api.XmppAccountEndpoint
import com.basstok.app.api.XmppAppPassword
import com.basstok.app.api.createXmppAppPassword
import com.basstok.app.api.revokeXmppAppPassword
import com.basstok.app.api.xmppAccountEndpoint
import com.basstok.app.api.xmppAppPasswords
import com.basstok.app.model.MemberIdentity
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first

private const val XmppClipboardMarker = "com.basstok.app.xmpp_clip"
private const val XmppClipboardLifetimeMillis = 60_000L

// The personal Profile owns discovery
// and navigation. The authenticated Account supplies the available endpoint.
@Composable
internal fun AccountChatAppEntry(model: BasstokViewModel, owner: MemberIdentity, open: () -> Unit, history: () -> Unit) {
    var resumeGeneration by remember { mutableIntStateOf(0) }
    var activeResume by remember { mutableStateOf<Int?>(null) }
    var available by remember { mutableStateOf<XmppAccountEndpoint?>(null) }
    LifecycleResumeEffect(owner) {
        activeResume = ++resumeGeneration
        onPauseOrDispose {
            activeResume = null
            available = null
        }
    }
    val resume = activeResume
    LaunchedEffect(model, owner, resume) {
        if (resume == null) return@LaunchedEffect
        try {
            val endpoint = model.communication(owner) { xmppAccountEndpoint() }
            if (activeResume == resume) available = endpoint
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (activeResume == resume) available = null
        }
    }
    if (available != null) AccountRow(stringResource(R.string.chat_app_connect), tag = "account-chat-app", action = open)
    if (available?.readableHistoryRecovery == true)
        AccountRow(stringResource(R.string.xmpp_history_title), tag = "account-messages-history", action = history)
}

private data class ChatAppAccess(val endpoint: XmppAccountEndpoint, val passwords: List<String>)

private sealed interface ChatAppPasswordChange {
    class Create : ChatAppPasswordChange
    class Revoke(val id: String) : ChatAppPasswordChange
}

private fun passwordReference(id: String, passwords: List<String>): String {
    val prefix = id.take(12)
    return if (passwords.count { it.startsWith(prefix) } > 1) id else prefix
}

@Composable
internal fun AccountChatAppSettings(model: BasstokViewModel, owner: MemberIdentity, close: () -> Unit) {
    var resumeGeneration by remember { mutableIntStateOf(0) }
    var activeResume by remember { mutableStateOf<Int?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    var access by remember { mutableStateOf<ChatAppAccess?>(null) }
    var readError by remember { mutableStateOf<Int?>(null) }
    var change by remember { mutableStateOf<ChatAppPasswordChange?>(null) }
    var changeError by remember { mutableStateOf<Int?>(null) }
    var reveal by remember { mutableStateOf<XmppAppPassword?>(null) }
    var revoke by remember { mutableStateOf<String?>(null) }
    var copiedMarker by remember { mutableStateOf<String?>(null) }
    val clipboard = LocalContext.current.getSystemService(ClipboardManager::class.java)
    val window = LocalWindowInfo.current
    val onClose by rememberUpdatedState(close)
    fun clearLegacyClip(marker: String): Boolean {
        if (Build.VERSION.SDK_INT in 29..32 &&
            clipboard?.primaryClipDescription?.extras?.getString(XmppClipboardMarker) == marker) {
            clipboard.clearPrimaryClip()
            return true
        }
        return false
    }
    LaunchedEffect(copiedMarker, window) {
        val marker = copiedMarker ?: return@LaunchedEffect
        delay(XmppClipboardLifetimeMillis)
        if (!clearLegacyClip(marker) && !window.isWindowFocused) {
            // Android only exposes this clipboard to a focused app. If the
            // person is still pasting into another app, check again on return.
            snapshotFlow { window.isWindowFocused }.first { it }
            clearLegacyClip(marker)
        }
        if (copiedMarker == marker) copiedMarker = null
    }
    LifecycleResumeEffect(model, owner) {
        // A pause and resume can both happen before the next recomposition.
        activeResume = ++resumeGeneration
        onPauseOrDispose {
            activeResume = null
            change = null
            reveal = null
            revoke = null
            access = null
        }
    }
    DisposableEffect(clipboard) {
        onDispose { copiedMarker?.let(::clearLegacyClip) }
    }
    val resume = activeResume
    LaunchedEffect(model, owner, resume, reload) {
        if (resume == null) return@LaunchedEffect
        readError = null
        try {
            val current = model.communication(owner) {
                val endpoint = xmppAccountEndpoint() ?: return@communication null
                ChatAppAccess(endpoint, xmppAppPasswords())
            }
            if (activeResume == resume) {
                access = current
                if (current == null) onClose()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (activeResume == resume) readError = R.string.chat_app_load_error
        }
    }
    LaunchedEffect(model, owner, resume, change) {
        val action = change ?: return@LaunchedEffect
        val current = access ?: return@LaunchedEffect
        if (resume == null) return@LaunchedEffect
        changeError = null
        try {
            when (action) {
                is ChatAppPasswordChange.Create -> {
                    val issued = model.communication(owner) { createXmppAppPassword() }
                    require(issued.id !in current.passwords)
                    if (activeResume == resume && change == action) {
                        access = current.copy(passwords = current.passwords + issued.id)
                        reveal = issued
                        reload++
                    }
                }
                is ChatAppPasswordChange.Revoke -> {
                    model.communication(owner) { revokeXmppAppPassword(action.id) }
                    if (activeResume == resume && change == action) {
                        access = current.copy(passwords = current.passwords - action.id)
                        reload++
                    }
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (activeResume == resume && change == action) {
                changeError = when (action) {
                    is ChatAppPasswordChange.Create -> R.string.chat_app_create_error
                    is ChatAppPasswordChange.Revoke -> R.string.chat_app_revoke_error
                }
                access = null
                reload++
            }
        } finally {
            if (change == action) change = null
        }
    }
    val current = access
    if (current == null) {
        val error = readError
        if (error == null) CircularProgressIndicator(Modifier.padding(16.dp))
        else Column(Modifier.padding(16.dp)) {
            Text(stringResource(error), style = MaterialTheme.typography.bodyMedium)
            TextButton(onClick = { reload++ }) { Text(localized("Retry")) }
        }
        return
    }
    val canChange = resume != null && change == null
    val atLimit = current.passwords.size >= MaximumXmppAppPasswords
    Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.chat_app_description))
        Text(stringResource(R.string.chat_app_address), style = MaterialTheme.typography.titleSmall)
        SelectionContainer {
            Text(current.endpoint.jid, style = LocalTextStyle.current.copy(textDirection = TextDirection.Ltr))
        }
        Text(stringResource(R.string.chat_app_server, current.endpoint.host, current.endpoint.port))
        Text(stringResource(R.string.chat_app_transport))
        changeError?.let { Text(stringResource(it), color = MaterialTheme.colorScheme.error,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
        Button(onClick = { if (canChange && change == null) change = ChatAppPasswordChange.Create() },
            enabled = canChange && !atLimit, modifier = Modifier.testTag("chat-app-create")) {
            Text(stringResource(R.string.chat_app_create))
        }
        if (atLimit) Text(stringResource(R.string.chat_app_limit))
        if (change != null) CircularProgressIndicator()
        HorizontalDivider()
        Text(stringResource(R.string.chat_app_passwords), style = MaterialTheme.typography.titleMedium)
        if (current.passwords.isEmpty()) Text(stringResource(R.string.chat_app_none), Modifier.testTag("chat-app-empty"))
    }
    for (id in current.passwords) {
        val reference = passwordReference(id, current.passwords)
        ListItem(
            trailingContent = {
                TextButton(onClick = { revoke = id }, enabled = canChange,
                    modifier = Modifier.testTag("chat-app-revoke-$reference")) {
                    Text(stringResource(R.string.chat_app_revoke))
                }
            },
        ) { Text(stringResource(R.string.chat_app_password_reference, reference)) }
    }
    reveal?.let { issued ->
        ChatAppPasswordDialog(issued, passwordReference(issued.id, current.passwords),
            onCopied = { copiedMarker = it }, close = { reveal = null })
    }
    revoke?.takeIf { it in current.passwords }?.let { id ->
        AlertDialog(
            onDismissRequest = { revoke = null },
            title = { Text(stringResource(R.string.chat_app_password_reference, passwordReference(id, current.passwords))) },
            text = { Text(stringResource(R.string.chat_app_revoke_description)) },
            confirmButton = {
                TextButton(onClick = {
                    revoke = null
                    if (canChange && change == null) change = ChatAppPasswordChange.Revoke(id)
                }, modifier = Modifier.testTag("chat-app-revoke-confirm")) {
                    Text(stringResource(R.string.chat_app_revoke))
                }
            },
            dismissButton = { TextButton(onClick = { revoke = null }) { Text(localized("Cancel")) } },
        )
    }
}

@Composable
private fun ChatAppPasswordDialog(issued: XmppAppPassword, reference: String,
    onCopied: (String) -> Unit, close: () -> Unit) {
    val clipboard = requireNotNull(LocalContext.current.getSystemService(ClipboardManager::class.java))
    val canCopy = Build.VERSION.SDK_INT >= 29
    var copied by remember { mutableStateOf(false) }
    val label = stringResource(R.string.chat_app_password)
    AlertDialog(
        onDismissRequest = close,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { Text(stringResource(R.string.chat_app_password_reference, reference)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(stringResource(if (canCopy) R.string.chat_app_once else R.string.chat_app_once_legacy))
                Text(issued.password, Modifier.testTag("chat-app-password"),
                    style = LocalTextStyle.current.copy(textDirection = TextDirection.Ltr))
                if (copied && Build.VERSION.SDK_INT < 33) Text(stringResource(R.string.chat_app_copied),
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
        },
        confirmButton = {
            TextButton(onClick = close, modifier = Modifier.testTag("chat-app-password-done")) { Text(localized("Done")) }
        },
        dismissButton = if (!canCopy) null else { {
            TextButton(onClick = {
                val marker = if (Build.VERSION.SDK_INT < 33) UUID.randomUUID().toString() else null
                val clip = ClipData.newPlainText(label, issued.password)
                clip.description.extras = PersistableBundle().apply {
                    val sensitive = if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE
                        else "android.content.extra.IS_SENSITIVE"
                    putBoolean(sensitive, true)
                    if (marker != null) putString(XmppClipboardMarker, marker)
                }
                clipboard.setPrimaryClip(clip)
                if (marker != null) onCopied(marker)
                copied = true
            }, modifier = Modifier.testTag("chat-app-copy")) { Text(stringResource(R.string.chat_app_copy)) }
        } },
    )
}
