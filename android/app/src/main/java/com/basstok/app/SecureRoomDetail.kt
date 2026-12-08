package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.basstok.app.api.ApiFailure
import com.basstok.app.api.XmppRoom
import com.basstok.app.model.MemberIdentity
import com.basstok.app.secure.XmppChatLine
import com.basstok.app.secure.OmemoMaxBody
import com.basstok.app.secure.XmppAccessUnavailable
import com.basstok.app.secure.XmppDeviceUnavailable
import com.basstok.app.secure.XmppRoomDeviceReview
import com.basstok.app.secure.XmppRoomDevicesChanged
import com.basstok.app.secure.XmppRoomLine
import com.basstok.app.secure.XmppRoomMembershipChanged
import com.basstok.app.secure.XmppRoomReviewRequired
import com.basstok.app.secure.XmppRoomSelection
import com.basstok.app.secure.XmppRoomSendResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch


@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SecureRoomDetail(selection: XmppRoomSelection, back: (() -> Unit)?) {
    val chat = selection.chat
    var room by remember(selection) { mutableStateOf<XmppRoom?>(selection.room) }
    var lines by remember(selection) { mutableStateOf<List<XmppRoomLine>>(emptyList()) }
    var earlier by remember(selection) { mutableStateOf<String?>(null) }
    var later by remember(selection) { mutableStateOf<String?>(null) }
    var pending by remember(selection) { mutableStateOf(false) }
    var busy by remember(selection) { mutableStateOf(false) }
    var opened by remember(selection) { mutableStateOf(false) }
    var draft by remember(selection) { mutableStateOf("") }
    var feedback by remember(selection) { mutableStateOf<String?>(null) }
    var review by remember(selection) { mutableStateOf<List<XmppRoomDeviceReview>>(emptyList()) }
    var approved by remember(selection) { mutableStateOf<Set<String>>(emptySet()) }
    var typed by remember(selection, review.firstOrNull()?.binding) { mutableStateOf("") }
    var people by remember(selection) { mutableStateOf(false) }
    var removal by remember(selection) { mutableStateOf<MemberIdentity?>(null) }
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var foreground by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ -> foreground = lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }

    fun name(identity: MemberIdentity?): String = when (identity) {
        null -> localized("Group member")
        selection.owner -> localized("You")
        else -> selection.names[identity] ?: identity.accountId
    }

    suspend fun read(older: Boolean = false, initial: Boolean = false, next: String? = null) {
        val nextPage = if (older) chat.earlier(next, approved) else chat.refresh(next, approved)
        room = nextPage.room
        pending = nextPage.pending
        review = nextPage.reviews
        if (!nextPage.pending && draft.isBlank()) nextPage.draft?.let { draft = it }
        val merged = (nextPage.lines + lines).groupBy(XmppRoomLine::id).values.map { copies ->
            copies.firstOrNull { it.text != null } ?: copies.first()
        }.sortedBy(XmppRoomLine::at)
        lines = if (older && !initial) merged.take(128) else merged.takeLast(128)
        if (older) earlier = nextPage.earlier
        else later = nextPage.later
    }

    suspend fun perform(action: suspend () -> Unit) {
        if (busy) return
        busy = true
        feedback = null
        try { action() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (changed: XmppRoomReviewRequired) { review = changed.devices }
        catch (failure: Exception) {
            if ((failure is ApiFailure && (failure.status == 401 || failure.isDefinitivePresentationClosure)) ||
                failure is XmppAccessUnavailable) {
                room = null
                lines = emptyList()
                draft = ""
                review = emptyList()
                approved = emptySet()
            }
            feedback = localized(when (failure) {
                is XmppRoomMembershipChanged -> "Group membership changed. Refresh and review the current members."
                is XmppRoomDevicesChanged -> "A group device changed. Refresh to check the earlier send."
                is XmppDeviceUnavailable -> "Each group member needs an active device for encrypted messages."
                else -> "Couldn’t load this encrypted group. Try again."
            })
        } finally { busy = false }
    }

    suspend fun open() {
        read(older = true, initial = true)
        if (room?.joined == true) read()
        opened = true
    }
    LaunchedEffect(selection, foreground) {
        if (!foreground) return@LaunchedEffect
        if (!opened) perform { open() }
        while (true) {
            delay(8_000)
            if (!busy && room?.joined == true && later == null && review.isEmpty() && feedback == null)
                perform { read() }
        }
    }

    fun submit(text: String?) {
        val selected = room ?: return
        scope.launch {
            perform {
                val result = chat.send(text, selected, approved)
                if (text != null && result in listOf(XmppRoomSendResult.Accepted, XmppRoomSendResult.AwaitingReceipt) &&
                    draft == text) draft = ""
                read()
                feedback = when (result) {
                    XmppRoomSendResult.Accepted -> null
                    XmppRoomSendResult.AwaitingReceipt, XmppRoomSendResult.EarlierSubmission ->
                        localized("Send unconfirmed")
                    XmppRoomSendResult.MembershipChanged ->
                        localized("Group membership changed. Review the current members before sending again.")
                    XmppRoomSendResult.DevicesChanged ->
                        localized("A group device changed. Refresh to check the earlier send.")
                }
            }
        }
    }

    val trust = review.firstOrNull()
    if (trust != null) AlertDialog(
        onDismissRequest = { review = emptyList() },
        title = { Text(stringResource(R.string.secure_chat_changed_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(name(trust.member), style = MaterialTheme.typography.titleSmall)
                trust.previousFingerprint?.let {
                    Text(stringResource(R.string.secure_chat_previous_fingerprint))
                    Text(it, fontFamily = FontFamily.Monospace)
                }
                Text(stringResource(R.string.secure_chat_reported_fingerprint))
                Text(trust.fingerprint, fontFamily = FontFamily.Monospace)
                Text(stringResource(R.string.secure_chat_compare))
                OutlinedTextField(typed, { if (it.length <= 128) typed = it }, singleLine = true,
                    label = { Text(stringResource(R.string.secure_chat_checked_fingerprint)) })
            }
        },
        confirmButton = {
            TextButton(
                enabled = typed.filterNot(Char::isWhitespace).equals(
                    trust.fingerprint.filterNot(Char::isWhitespace), ignoreCase = true),
                onClick = {
                    approved = approved + trust.binding
                    review = review.drop(1)
                    if (review.isEmpty()) scope.launch { perform { read() } }
                },
            ) { Text(stringResource(R.string.secure_chat_verify)) }
        },
        dismissButton = { TextButton(onClick = { review = emptyList() }) { Text(localized("Cancel")) } },
    )

    if (people && room?.joined == true && removal == null) AlertDialog(
        onDismissRequest = { people = false },
        title = { Text(localized("Group members")) },
        text = {
            val current = checkNotNull(room)
            LazyColumn(Modifier.heightIn(max = 340.dp)) {
                items(current.members, key = { it.member }) { person ->
                    ListItem(
                        headlineContent = { Text(name(person.member)) },
                        supportingContent = if (person.member == current.founder) {
                            { Text(localized("Group creator")) }
                        } else null,
                        trailingContent = if (current.founder == selection.owner && person.member != selection.owner) {
                            { TextButton(onClick = { removal = person.member }) { Text(localized("Remove")) } }
                        } else null,
                    )
                }
                items(current.pending, key = { it.member }) { person ->
                    ListItem(headlineContent = { Text(name(person.member)) },
                        supportingContent = { Text(localized("Invited")) },
                        trailingContent = {
                            TextButton(onClick = { removal = person.member }) { Text(localized("Remove")) }
                        })
                }
            }
        },
        confirmButton = { TextButton(onClick = { people = false }) { Text(localized("Done")) } },
    )
    removal?.let { member ->
        AlertDialog(
            onDismissRequest = { removal = null },
            title = { Text(localized("Remove {0}?", name(member))) },
            confirmButton = {
                TextButton(onClick = {
                    removal = null
                    scope.launch { perform { room = chat.changeMember(member, remove = true); read() } }
                }) { Text(localized("Remove")) }
            },
            dismissButton = { TextButton(onClick = { removal = null }) { Text(localized("Cancel")) } },
        )
    }

    Column(Modifier.fillMaxSize().imePadding().testTag("secure-room")) {
        TopAppBar(
            title = { Text(room?.title.orEmpty(), maxLines = 1, overflow = TextOverflow.Ellipsis) },
            windowInsets = WindowInsets(0, 0, 0, 0),
            navigationIcon = {
                if (back != null) IconButton(onClick = back) {
                    Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                }
            },
            actions = {
                if (room?.joined == true) TextButton({ people = true }, enabled = !busy,
                    modifier = Modifier.testTag("secure-room-members")) { Text(localized("Members")) }
                IconButton(onClick = { scope.launch { perform { if (opened) read() else open() } } }, enabled = !busy) {
                    Icon(painterResource(R.drawable.ms_refresh), stringResource(R.string.secure_chat_refresh))
                }
            },
        )
        val selected = room
        feedback?.let { Text(it, Modifier.padding(12.dp).semantics { liveRegion = LiveRegionMode.Polite },
            style = MaterialTheme.typography.bodySmall) }
        if (busy && lines.isEmpty()) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (selected != null && !selected.joined) {
            Text(localized("You’ve been invited to this encrypted group."), Modifier.padding(16.dp))
            Button(onClick = {
                val invitation = selected.invitation ?: return@Button
                scope.launch { perform { room = chat.accept(invitation); open() } }
            }, enabled = !busy, modifier = Modifier.padding(horizontal = 16.dp).testTag("join-encrypted-group")) {
                Text(localized("Join group"))
            }
        } else if (selected != null) {
            LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
                earlier?.let { cursor ->
                    item("earlier") { TextButton(onClick = { scope.launch { perform { read(older = true, next = cursor) } } },
                        enabled = !busy) { Text(stringResource(R.string.secure_chat_earlier)) } }
                }
                items(lines, key = XmppRoomLine::id) { line ->
                    EncryptedMessageLine(XmppChatLine(line.id, line.at, line.mine, line.text),
                        sender = if (line.mine) null else name(line.sender))
                }
                later?.let { cursor ->
                    item("later") { TextButton(onClick = { scope.launch { perform { read(next = cursor) } } },
                        enabled = !busy) { Text(stringResource(R.string.secure_chat_newer)) } }
                }
            }
            if (pending) {
                Text(stringResource(R.string.secure_chat_pending), Modifier.padding(horizontal = 16.dp),
                    style = MaterialTheme.typography.bodySmall)
                TextButton(onClick = { submit(null) }, enabled = !busy, modifier = Modifier.testTag("secure-room-retry")) {
                    Text(stringResource(R.string.secure_chat_retry))
                }
            } else if (selected.members.size < 2 || selected.pending.isNotEmpty()) {
                Text(localized("Messages can be sent when the invited members have joined."),
                    Modifier.padding(12.dp), style = MaterialTheme.typography.bodySmall)
            }
            Row(Modifier.padding(12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.Bottom) {
                OutlinedTextField(draft, {
                    if (it.length <= OmemoMaxBody && it.encodeToByteArray().size <= OmemoMaxBody) draft = it
                }, enabled = !busy && !pending, label = { Text(localized("Message")) }, maxLines = 4,
                    modifier = Modifier.weight(1f).testTag("secure-room-body"))
                FilledIconButton(onClick = { submit(draft) },
                    enabled = !busy && !pending && draft.isNotBlank() && selected.members.size >= 2 &&
                        selected.pending.isEmpty(), modifier = Modifier.testTag("secure-room-send")) {
                    Icon(painterResource(R.drawable.ms_send), localized("Send"))
                }
            }
        }
    }
}
