package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.basstok.app.model.CallMedia

@Composable
internal fun ContactsSurface(
    state: AppState, model: BasstokViewModel, onNumber: (String) -> Unit, offerPhoneSelection: Boolean = true,
) {
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(20.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp)) {
        if (offerPhoneSelection) PhoneContactButton(model.sessionEpoch, !state.busy, selected = onNumber)
        val available = state.chats.filter { chat -> chat.participantIds.any { it != state.memberId } }
        if (available.isEmpty()) {
            Text(localized("Start a message and connect to make audio or video calls in Basstok."))
            TextButton(onClick = { model.navigate(Destination.Messages) }) { Text(localized("Open Messages")) }
        }
        available.forEach { chat ->
            Text(chat.displayTitle(state.memberId), style = MaterialTheme.typography.titleMedium)
            if (chat.canStartCall(state.memberId, state.memberConnections)) {
                OutlinedButton(onClick = { model.presentCall(AndroidCallLaunch.Start(chat.id, CallMedia.Audio)) }) {
                    Icon(painterResource(R.drawable.ms_call), null)
                    Spacer(Modifier.width(8.dp))
                    Text(localized("Audio Call"))
                }
                OutlinedButton(onClick = { model.presentCall(AndroidCallLaunch.Start(chat.id, CallMedia.Video)) }) {
                    Icon(painterResource(R.drawable.ms_videocam), null)
                    Spacer(Modifier.width(8.dp))
                    Text(localized("Video Call"))
                }
            } else {
                TextButton(onClick = { model.openChat(chat.id) }) { Text(localized("Open message")) }
            }
        }
        if (state.chatNextOffset != null) TextButton(onClick = model::loadMoreChats, enabled = !state.refreshing) {
            Text(localized("Load more"))
        }
    }
}

@Composable
internal fun BasstokSurface(state: AppState, model: BasstokViewModel, onChat: () -> Unit, onConnectEmail: () -> Unit, onFax: () -> Unit) {
    val uriHandler = LocalUriHandler.current
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(20.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp)) {
        Text(localized("Your calls, messages and fax together."), style = MaterialTheme.typography.headlineMedium)
        Text(localized("Call a number, start a private message or send a document."))
        Button(onClick = { model.navigate(Destination.Calls) }, modifier = Modifier.testTag("basstok-call")) { Text(localized("Call")) }
        OutlinedButton(onClick = onChat, modifier = Modifier.testTag("basstok-message")) { Text(localized("New message")) }
        OutlinedButton(onClick = onFax, modifier = Modifier.testTag("basstok-fax")) { Text(localized("Send fax")) }
        HorizontalDivider()
        TextButton(onClick = onConnectEmail, enabled = state.signedIn && !state.busy,
            modifier = Modifier.testTag("connect-email")) { Text(localized("Connect email")) }
        TextButton(onClick = { model.navigate(Destination.Communities) }) { Text(localized("Communities")) }
        Text(localized("Explore posts and shared interests when you want to."), style = MaterialTheme.typography.bodyMedium)
        TextButton(onClick = { model.navigate(Destination.Activity) }) { Text(localized("Updates")) }
        TextButton(onClick = { uriHandler.openUri("https://github.com/basstok") }) { Text(localized("Public API")) }
    }
}
