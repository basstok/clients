package com.basstok.app



import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle

@Composable
internal fun ForegroundPhoneCallDialog(model: BasstokViewModel, epoch: Long) {
    val owner = model.foregroundPhoneCalls
    val state by owner.state.collectAsStateWithLifecycle()
    val accountOrigin by model.phoneRuntime.callOrigin.collectAsStateWithLifecycle()
    val cleanup by owner.cleanup.state.collectAsStateWithLifecycle()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val call = state.call
    if ((call != null || state.outgoingNumber != null) && cleanup == PhoneCleanupState.Idle) key(epoch, state.attemptId ?: call?.id) {
        fun answer() {
            val id = call?.id ?: return
            if (model.sessionEpoch.value != epoch || !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) return
            owner.answer(id, model.phoneRuntime::controller)
        }
        fun dismiss() {
            state.attemptId?.let(owner::cancelAttempt) ?: call?.id?.let(owner::dismiss)
        }
        AlertDialog(
            onDismissRequest = ::dismiss,
            title = { Text(localized(if (state.outgoingNumber != null) "Phone calls" else "Incoming phone call")) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    if (state.outgoingNumber == null) Text(localized("External caller"))
                    Text(state.outgoingNumber ?: call?.remoteAddress.orEmpty())
                    accountOrigin?.let { Text(it.removePrefix("https://")) }
                    if (state.answering && !state.live) Text(localized("Connecting call…"))
                }
            },
            confirmButton = {
                if (!state.answering) TextButton(onClick = ::answer) { Text(localized("Answer")) }
                else if (state.live) TextButton(onClick = { call?.id?.let(owner::mute) }) {
                    Text(localized(if (state.muted) "Unmute" else "Mute"))
                }
            },
            dismissButton = {
                TextButton(onClick = ::dismiss) {
                    Text(localized(if (state.answering) "Leave call" else "Ignore"))
                }
            },
        )
    }
    state.error?.takeIf { cleanup == PhoneCleanupState.Idle }?.let { error ->
        AlertDialog(onDismissRequest = owner::dismissError, text = { Text(localized(error)) },
            confirmButton = { TextButton(onClick = owner::dismissError) { Text(localized("Done")) } })
    }
}

@Composable
internal fun PhoneCleanupNotice(model: BasstokViewModel) {
    val cleanup = model.foregroundPhoneCalls.cleanup
    val state by cleanup.state.collectAsStateWithLifecycle()
    if (state == PhoneCleanupState.Failed) {
        AlertDialog(onDismissRequest = {}, title = { Text(localized("Phone calls")) },
            text = { Text(localized("Couldn’t finish closing the call. Retry to restore call audio.")) },
            confirmButton = { TextButton(onClick = cleanup::retry) { Text(localized("Retry")) } })
    }
}
