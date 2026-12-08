package com.basstok.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.maxLength
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.compose.LifecycleResumeEffect
import com.basstok.app.api.XmppHistorySelection
import com.basstok.app.api.XmppHistoryLifecycle
import com.basstok.app.model.MemberIdentity
import com.basstok.app.secure.XmppDeviceUnavailable
import com.basstok.app.secure.XmppHistoryKeyRequired
import com.basstok.app.secure.XmppHistoryKeyStatus
import com.basstok.app.secure.XmppHistoryOutcome
import com.basstok.app.secure.historyKeyFromCode
import javax.crypto.AEADBadTagException
import kotlinx.coroutines.CancellationException

private sealed interface HistoryAction {
    data object Backup : HistoryAction
    data object Restore : HistoryAction
    data object RestoreFromAndroid : HistoryAction
    data object Reveal : HistoryAction
    class SetAutomatic(val enabled: Boolean, val expectedRevision: ULong? = null) : HistoryAction
    class Maintain(val change: XmppHistoryLifecycle, val expected: XmppHistorySelection) : HistoryAction
}
private sealed interface HistoryResult {
    class Progress(val outcome: XmppHistoryOutcome) : HistoryResult
    class Key(val text: String) : HistoryResult
    class Managed(val change: XmppHistoryLifecycle, val selection: XmppHistorySelection) : HistoryResult
    class Automatic(val accepted: Boolean, val enabled: Boolean) : HistoryResult
    class AndroidRestore(val status: XmppHistoryKeyStatus, val outcome: XmppHistoryOutcome?) : HistoryResult
}
private data class HistorySettings(val selection: XmppHistorySelection, val mayDiscard: Boolean,
                                   val automaticEnabled: Boolean, val providerAvailable: Boolean)
private val ProtectedDialog = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn)


@Composable
internal fun AccountMessagesHistory(model: BasstokViewModel, owner: MemberIdentity) {
    var resumeGeneration by remember { mutableIntStateOf(0) }
    var resume by remember { mutableStateOf<Int?>(null) }
    var selection by remember { mutableStateOf<XmppHistorySelection?>(null) }
    var action by remember { mutableStateOf<HistoryAction?>(null) }
    var maintenance by remember { mutableStateOf<HistoryAction.Maintain?>(null) }
    var mayDiscard by remember { mutableStateOf(false) }
    var automaticEnabled by remember { mutableStateOf(false) }
    var providerAvailable by remember { mutableStateOf(false) }
    var confirmAutomaticRevision by remember { mutableStateOf<ULong?>(null) }
    var outcome by remember { mutableStateOf<Int?>(null) }
    var failed by remember { mutableStateOf(false) }
    var showRestore by remember { mutableStateOf(false) }
    val entry = remember { TextFieldState() }
    var revealed by remember { mutableStateOf<String?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    fun clearEntry() = entry.edit { replace(0, length, "") }
    LifecycleResumeEffect(model, owner) {
        resume = ++resumeGeneration
        onPauseOrDispose {
            resume = null
            selection = null
            action = null
            maintenance = null
            mayDiscard = false
            automaticEnabled = false
            providerAvailable = false
            confirmAutomaticRevision = null
            outcome = null
            failed = false
            showRestore = false
            clearEntry()
            revealed = null
        }
    }
    val visible = resume
    LaunchedEffect(model, owner, visible, reload) {
        if (visible == null) return@LaunchedEffect
        try {
            val current = model.withKnownMessagesHistory(owner) {
                val value = selection()
                HistorySettings(value, canDiscard(value), automaticPreference(value) == true, canUseAutomaticBackup())
            }
            if (resume == visible) {
                selection = current.selection
                mayDiscard = current.mayDiscard
                automaticEnabled = current.automaticEnabled
                providerAvailable = current.providerAvailable
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            if (resume == visible) {
                outcome = R.string.xmpp_history_error
                failed = true
            }
        }
    }
    LaunchedEffect(model, owner, visible, action) {
        val work = action ?: return@LaunchedEffect
        if (visible == null) return@LaunchedEffect
        try {
            val result = model.withKnownMessagesHistory(owner) {
                when (work) {
                    HistoryAction.Backup -> HistoryResult.Progress(backup())
                    HistoryAction.Restore -> HistoryResult.Progress(restore(entry.text.toString()))
                    HistoryAction.RestoreFromAndroid ->
                        restoreFromAndroid().let { (status, restored) -> HistoryResult.AndroidRestore(status, restored) }
                    HistoryAction.Reveal -> HistoryResult.Key(recoveryCode())
                    is HistoryAction.SetAutomatic ->
                        HistoryResult.Automatic(setAutomatic(work.enabled, work.expectedRevision), work.enabled)
                    is HistoryAction.Maintain -> HistoryResult.Managed(work.change, maintain(work.change, work.expected) { current ->
                        if (resume == visible) {
                            selection = current
                            outcome = R.string.xmpp_history_delete_more
                        }
                    })
                }
            }
            if (resume != visible) return@LaunchedEffect
            when (result) {
                is HistoryResult.Key -> revealed = result.text
                is HistoryResult.Automatic -> {
                    failed = !result.accepted
                    outcome = when {
                        !result.accepted -> R.string.xmpp_history_android_unavailable
                        result.enabled -> R.string.xmpp_history_automatic_enabled
                        else -> R.string.xmpp_history_automatic_disabled
                    }
                    if (result.accepted) {
                        automaticEnabled = result.enabled
                        if (result.enabled) model.requestAutomaticMessagesBackup(owner)
                    }
                }
                is HistoryResult.AndroidRestore -> {
                    when (result.outcome) {
                        XmppHistoryOutcome.Complete -> {
                            showRestore = false
                            clearEntry()
                            outcome = R.string.xmpp_history_restored
                        }
                        XmppHistoryOutcome.More -> outcome = R.string.xmpp_history_more
                        else -> {
                            outcome = if (result.status == XmppHistoryKeyStatus.Ineligible)
                                R.string.xmpp_history_android_unavailable else R.string.xmpp_history_android_missing
                            showRestore = true
                        }
                    }
                }
                is HistoryResult.Managed -> {
                    selection = result.selection
                    if (result.change == XmppHistoryLifecycle.Clear) automaticEnabled = false
                    outcome = when {
                        result.change == XmppHistoryLifecycle.Discard -> R.string.xmpp_history_discarded
                        result.selection.retirementPending -> R.string.xmpp_history_delete_more
                        else -> R.string.xmpp_history_cleared
                    }
                    reload++
                }
                is HistoryResult.Progress -> {
                    outcome = when (result.outcome) {
                        XmppHistoryOutcome.More -> R.string.xmpp_history_more
                        XmppHistoryOutcome.Empty -> if (work == HistoryAction.Backup) R.string.xmpp_history_no_messages
                            else R.string.xmpp_history_empty
                        XmppHistoryOutcome.Complete ->
                            if (work == HistoryAction.Backup) R.string.xmpp_history_saved else R.string.xmpp_history_restored
                    }
                    if (work == HistoryAction.Restore && result.outcome != XmppHistoryOutcome.More) {
                        showRestore = false
                        clearEntry()
                    }
                    reload++
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (resume == visible) {
                failed = true
                outcome = when (failure) {
                    is XmppDeviceUnavailable -> R.string.xmpp_history_device
                    is XmppHistoryKeyRequired, is AEADBadTagException -> R.string.xmpp_history_wrong_key
                    else -> R.string.xmpp_history_error
                }
                if (work is HistoryAction.Maintain || work is HistoryAction.SetAutomatic) reload++
                if (work == HistoryAction.RestoreFromAndroid) showRestore = true
            }
        } finally {
            if (resume == visible) action = null
        }
    }
    fun begin(next: HistoryAction) {
        outcome = null
        failed = false
        action = next
    }
    Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.xmpp_history_description))
        if (!showRestore) outcome?.let {
            Text(stringResource(it), color = if (failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.testTag("messages-history-status").semantics { liveRegion = LiveRegionMode.Polite })
        }
        if (action != null || (selection == null && !failed)) CircularProgressIndicator()
        if (action is HistoryAction.Maintain && selection?.retirementPending == true)
            TextButton(onClick = { action = null }) { Text(localized("Pause")) }
        val selected = selection
        if (selected == null && failed) {
            TextButton(onClick = { outcome = null; failed = false; reload++ }) { Text(localized("Retry")) }
        }
        if (selected != null) {
            if (automaticEnabled || providerAvailable) {
                val control = if (automaticEnabled) R.string.xmpp_history_automatic_turn_off else R.string.xmpp_history_automatic_offer
                TextButton(onClick = {
                    if (automaticEnabled) begin(HistoryAction.SetAutomatic(false))
                    else confirmAutomaticRevision = selected.revision
                }, enabled = action == null &&
                    (automaticEnabled || (!selected.retirementPending && selected.pendingRequestId == null)),
                    modifier = Modifier.testTag("messages-history-automatic")) {
                    Text(stringResource(control))
                }
            }
            Button(onClick = { begin(HistoryAction.Backup) }, enabled = visible != null && action == null &&
                !mayDiscard && !(selected.head == null && selected.retirementPending),
                modifier = Modifier.testTag("messages-history-backup")) { Text(stringResource(R.string.xmpp_history_save)) }
            if (selected.head != null) {
                TextButton(onClick = { begin(HistoryAction.RestoreFromAndroid) }, enabled = action == null,
                    modifier = Modifier.testTag("messages-history-restore")) {
                    Text(stringResource(if (outcome == R.string.xmpp_history_more && !showRestore)
                        R.string.xmpp_history_continue else R.string.xmpp_history_restore))
                }
                TextButton(onClick = { begin(HistoryAction.Reveal) }, enabled = action == null,
                    modifier = Modifier.testTag("messages-history-show-key")) { Text(stringResource(R.string.xmpp_history_show_key)) }
            }
            if (mayDiscard) TextButton(
                onClick = { maintenance = HistoryAction.Maintain(XmppHistoryLifecycle.Discard, selected) },
                enabled = action == null, modifier = Modifier.testTag("messages-history-discard"),
            ) { Text(stringResource(R.string.xmpp_history_discard_pending)) }
            if (selected.head != null && selected.pendingRequestId == null && !selected.retirementPending)
                TextButton(onClick = { maintenance = HistoryAction.Maintain(XmppHistoryLifecycle.Clear, selected) },
                    enabled = action == null, modifier = Modifier.testTag("messages-history-clear")) {
                    Text(stringResource(R.string.xmpp_history_clear), color = MaterialTheme.colorScheme.error)
                }
            if (selected.retirementPending) TextButton(
                onClick = { begin(HistoryAction.Maintain(XmppHistoryLifecycle.Retire, selected)) },
                enabled = action == null, modifier = Modifier.testTag("messages-history-retire"),
            ) { Text(stringResource(R.string.xmpp_history_clear_continue)) }
        }
    }
    confirmAutomaticRevision?.let { revision ->
        AutomaticMessagesBackupConfirmation(
            onEnable = {
                confirmAutomaticRevision = null
                begin(HistoryAction.SetAutomatic(true, revision))
            },
            onDismiss = { confirmAutomaticRevision = null },
        )
    }
    maintenance?.let { task ->
        val discard = task.change == XmppHistoryLifecycle.Discard
        val title = if (discard) R.string.xmpp_history_discard_pending else R.string.xmpp_history_clear
        AlertDialog(
            onDismissRequest = { maintenance = null },
            title = { Text(stringResource(title)) },
            text = { Text(stringResource(if (discard) R.string.xmpp_history_discard_description
                else R.string.xmpp_history_clear_description)) },
            confirmButton = {
                TextButton(onClick = { maintenance = null; begin(task) }, modifier = Modifier.testTag("messages-history-confirm-maintenance")) {
                    Text(stringResource(title), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = { TextButton(onClick = { maintenance = null }) { Text(localized("Cancel")) } },
        )
    }
    if (showRestore) AlertDialog(
        onDismissRequest = { if (action == null) { showRestore = false; clearEntry(); outcome = null } },
        title = { Text(stringResource(R.string.xmpp_history_restore)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(R.string.xmpp_history_key_input))
                OutlinedSecureTextField(state = entry, label = { Text(stringResource(R.string.xmpp_history_key)) },
                    enabled = action == null, inputTransformation = InputTransformation.maxLength(46),
                    textObfuscationMode = TextObfuscationMode.Hidden,
                    modifier = Modifier.fillMaxWidth().testTag("messages-history-key-input"))
                outcome?.let {
                    Text(stringResource(it), color = if (failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface,
                        modifier = Modifier.testTag("messages-history-status").semantics { liveRegion = LiveRegionMode.Polite })
                }
            }
        },
        confirmButton = {
            TextButton(onClick = { begin(HistoryAction.Restore) }, enabled = action == null &&
                runCatching { historyKeyFromCode(entry.text.toString()).fill(0) }.isSuccess,
                modifier = Modifier.testTag("messages-history-confirm-restore")) {
                Text(stringResource(if (outcome == R.string.xmpp_history_more) R.string.xmpp_history_continue else R.string.xmpp_history_restore))
            }
        },
        dismissButton = {
            TextButton(onClick = { showRestore = false; clearEntry(); outcome = null }, enabled = action == null) { Text(localized("Cancel")) }
        },
        properties = ProtectedDialog,
    )
    revealed?.let { code ->
        AlertDialog(
            onDismissRequest = { revealed = null },
            title = { Text(stringResource(R.string.xmpp_history_key)) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(stringResource(R.string.xmpp_history_key_save))
                    SelectionContainer {
                        Text(code, Modifier.testTag("messages-history-visible-key"), style = MaterialTheme.typography.bodyLarge)
                    }
                }
            },
            confirmButton = { TextButton(onClick = { revealed = null }) { Text(localized("Done")) } },
            properties = ProtectedDialog,
        )
    }
}

@Composable
internal fun AutomaticMessagesBackupConfirmation(onEnable: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.xmpp_history_automatic_offer)) },
        text = { Text(stringResource(R.string.xmpp_history_automatic_description)) },
        confirmButton = {
            TextButton(onClick = onEnable, modifier = Modifier.testTag("messages-history-automatic-confirm")) {
                Text(stringResource(R.string.xmpp_history_automatic_enable))
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(localized("Cancel")) } },
    )
}
