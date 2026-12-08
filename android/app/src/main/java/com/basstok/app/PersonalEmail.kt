package com.basstok.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import android.graphics.Bitmap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.retain.retain
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.basstok.app.api.*
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import java.time.Instant
import java.util.UUID

internal fun emailStatusText(status: EmailSendStatus) = localized(when (status) {
    EmailSendStatus.accepted -> "Accepted by your email provider"
    EmailSendStatus.failed -> "Email was not sent"
    EmailSendStatus.unconfirmed -> "Sending not confirmed. Check your sent mail before sending again."
})

private val MailFolder.label: Int get() = when (this) {
    MailFolder.Inbox -> R.string.comm_inbox
    MailFolder.Archive -> R.string.comm_archive
    MailFolder.Sent -> R.string.comm_sent
    MailFolder.Drafts -> R.string.comm_drafts
    MailFolder.Junk -> R.string.comm_junk
    MailFolder.Trash -> R.string.comm_deleted
}

private fun emailCorrespondent(raw: String): String =
    if (canonicalEmailPhotoAddress(raw) != null && '<' in raw)
        raw.substringBefore('<').trim().trim('"').ifBlank { raw } else raw

private val OwnedEmail.correspondent: String get() = when (val kind = delivery) {
    is MailDelivery.Received -> kind.from
    is MailDelivery.Historical -> kind.from
    is MailDelivery.Outgoing -> kind.recipients.joinToString(", ")
    is MailDelivery.Draft -> kind.value.to
}

private fun OwnedEmail.replyDraft(all: Boolean): MailEditing {
    fun claimedMailbox(from: String): String {
        val candidate = if ('<' in from && from.trim().endsWith('>')) from.substringAfterLast('<').trim().dropLast(1) else from.trim()
        return newMessageEmailAddress(candidate).orEmpty()
    }
    val exact = when (val kind = delivery) {
        is MailDelivery.Received -> kind.replyAddresses.orEmpty().joinToString(", ")
            .ifEmpty { if (kind.hasReplyTo) "" else claimedMailbox(kind.from) }
        is MailDelivery.Historical -> kind.replyAddresses.orEmpty().joinToString(", ")
            .ifEmpty { if (kind.hasReplyTo) "" else claimedMailbox(kind.from) }
        is MailDelivery.Outgoing -> kind.recipients.joinToString(", ")
        is MailDelivery.Draft -> error("Draft has no Reply action")
    }
    val subject = if (subject.isBlank() || subject.startsWith("Re:", true)) subject else "Re: $subject"
    return MailEditing(draft = MailDraft(to = if (all) replyTo.joinToString(", ") else exact, subject = subject,
        cc = if (all) replyCc.joinToString(", ") else "", reply = key),
        replyFrom = (delivery as? MailDelivery.Received)?.recipient)
}

internal class PersonalEmailController {
    var mailbox by mutableStateOf<OwnedMailbox?>(null)
    var missing by mutableStateOf(false)
    var sending by mutableStateOf<MailSending?>(null)
    var inbox by mutableStateOf<MailSummaryPage?>(null)
    var editing by mutableStateOf<MailEditing?>(null)

    fun revoke() {
        mailbox = null
        inbox = null
        sending = null
        editing = null
        missing = false
    }
}

internal class MailEditing(initial: OwnedEmail? = null, draft: MailDraft = MailDraft(), val replyFrom: String? = null) {
    val creationId: UUID = (initial?.delivery as? MailDelivery.Draft)?.creationId?.let(UUID::fromString) ?: UUID.randomUUID()
    var saved by mutableStateOf(initial)
    var value by mutableStateOf((initial?.delivery as? MailDelivery.Draft)?.value ?: draft)
    // Frozen across an ambiguous save so no revised input is replayed under the creation identity.
    var saving by mutableStateOf<MailDraft?>(null)
    var pendingSubmission by mutableStateOf(false)
    var outcome by mutableStateOf<EmailSendStatus?>(null)
}

// One optional visible-set read owner. Cache both positive and negative
// completed selections for this screen, never a copy of its address book.
private class EmailContactPhotoWindow {
    private var revision: Long? = null
    private var lastReader: EmailKey? = null
    private val resolved = mutableSetOf<String>()
    private val selected = mutableMapOf<String, SavedContactEmailPhoto>()
    private val decoded = mutableSetOf<String>()
    val photos = mutableStateMapOf<String, Bitmap>()

    fun clear() {
        revision = null; resolved.clear(); selected.clear(); decoded.clear(); photos.clear()
    }

    suspend fun resolve(model: BasstokViewModel, owner: MemberIdentity, reader: EmailKey?, addresses: List<String>) {
        if (reader != lastReader) {
            resolved.clear()
            lastReader = reader
        }
        if (resolved.size > 128 || selected.size > 128) {
            val retained = addresses.toSet()
            resolved.retainAll(retained); selected.keys.retainAll(retained)
            decoded.retainAll(retained); photos.keys.retainAll(retained)
        }
        try {
            for (batch in addresses.filterNot { it in resolved }.chunked(20)) {
                val value = model.communication(owner) { savedContactEmailPhotos(owner, batch) }
                if (revision != null && revision != value.revision) {
                    // Do not combine photos proved against different owner books.
                    clear()
                }
                revision = value.revision
                resolved.addAll(batch)
                val byAddress = value.items.associateBy { it.address }
                for (address in batch) {
                    val latest = byAddress[address]
                    if (latest == selected[address]) continue
                    if (latest == null) selected.remove(address) else selected[address] = latest
                    decoded.remove(address)
                    photos.remove(address)
                }
            }
            for (address in addresses.filterNot { it in decoded }) {
                val photo = selected[address] ?: continue
                val bytes = model.communication(owner) { savedContactEmailPhoto(photo) }
                val image = bytes?.let { withContext(Dispatchers.Default) { avatarThumbnail(it, 160) } }
                kotlinx.coroutines.currentCoroutineContext().ensureActive()
                if (model.communicationOwner() != owner) throw CancellationException()
                decoded.add(address)
                if (image != null) photos[address] = image
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            if (error is ApiFailure && (error.isDefinitivePresentationClosure || error.status == 409)) clear()
        }
    }
}

private fun LazyListState.visiblePhotoAddresses(addresses: Map<String, String?>): List<String> =
    layoutInfo.visibleItemsInfo.mapNotNull { (it.key as? String)?.let(addresses::get) }

@Composable
internal fun PersonalEmail(
    model: BasstokViewModel, owner: MemberIdentity, controller: PersonalEmailController,
    recipient: String?, onRecipientConsumed: () -> Unit, onBack: () -> Unit,
) {
    var folder by retain(controller) { mutableStateOf<MailFolder?>(if (controller.missing) null else MailFolder.Inbox) }
    val searchField = retain(controller) { TextFieldState() }
    val query by remember(searchField) { derivedStateOf { searchField.text.toString().trim() } }
    var readerKey by retain(controller) { mutableStateOf<EmailKey?>(null) }
    var reader by remember(readerKey) { mutableStateOf<OwnedEmail?>(null) }
    var thread by remember(readerKey) { mutableStateOf<List<OwnedEmail>>(emptyList()) }
    var threadBefore by remember(readerKey) { mutableStateOf<ULong?>(null) }
    var moving by remember(readerKey) { mutableStateOf(false) }
    var readerBusy by remember(readerKey) { mutableStateOf(false) }
    var readerFailure by remember(readerKey) { mutableStateOf(false) }
    var readerRetry by remember(readerKey) { mutableIntStateOf(0) }
    var page by remember(controller, folder, query) { mutableStateOf<MailSummaryPage?>(null) }
    var loading by remember { mutableStateOf(false) }
    var action by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf(false) }
    var refresh by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    val mailbox = controller.mailbox
    val editing = controller.editing

    val inboxListState = rememberLazyListState()
    val readerListState = key(readerKey) { rememberLazyListState() }
    val search = key(folder) { rememberSearchBarState() }
    var inboxMounted by remember { mutableStateOf(false) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val epoch by model.sessionEpoch.collectAsState()
    var photoForeground by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ ->
            photoForeground = lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val photoWindow = remember(owner, epoch, mailbox, refresh, photoForeground) { EmailContactPhotoWindow() }
    val inboxById = remember(page) { page?.items.orEmpty().associate { it.key.id to it.contactPhotoAddress } }
    val threadById = remember(thread) { thread.associate { it.key.id to it.contactPhotoAddress } }
    val photoAddresses by remember(inboxById, threadById, readerListState, photoForeground, editing, mailbox) {
        derivedStateOf {
            if (!photoForeground || editing != null || mailbox == null) emptyList()
            else buildSet {
                if (inboxMounted) addAll(inboxListState.visiblePhotoAddresses(inboxById))
                addAll(readerListState.visiblePhotoAddresses(threadById))
            }.sorted()
        }
    }
    LaunchedEffect(photoWindow, readerKey, photoAddresses) {
        if (photoForeground && editing == null && mailbox != null && model.communicationOwner() == owner)
            photoWindow.resolve(model, owner, readerKey, photoAddresses)
    }
    fun displayedPhoto(address: String?): Bitmap? =
        if (photoForeground && model.communicationOwner() == owner)
            address?.let { photoWindow.photos[it] } else null

    fun resetList(next: MailFolder?) {
        readerKey = null
        folder = next
        searchField.edit { replace(0, length, "") }
        page = null
        failure = false
    }
    fun closeReader() {
        readerKey = null
    }
    fun closeEditor() {
        controller.editing = null
        failure = false
        refresh++
    }
    fun back() {
        when {
            editing != null && action -> Unit
            editing != null && (editing.saving != null || editing.pendingSubmission) -> onBack()
            editing != null && editing.value != ((editing.saved?.delivery as? MailDelivery.Draft)?.value ?: MailDraft()) ->
                onBack() // The in-memory buffer stays with the exact owner when leaving Email.
            editing != null -> closeEditor()
            readerKey != null -> closeReader()
            folder != null -> resetList(null)
            else -> onBack()
        }
    }
    fun fail(error: Exception) {
        if (error is CancellationException) throw error
        if (error is ApiFailure && error.isDefinitivePresentationClosure) {
            controller.revoke()
            closeReader()
            page = null
        }
        failure = true
    }

    fun failReader(key: EmailKey, error: Exception) {
        if (error is CancellationException) throw error
        if (error is ApiFailure && error.isDefinitivePresentationClosure) fail(error)
        else if (readerKey == key) readerFailure = true
    }

    suspend fun readPage(before: ULong? = null) {
        val selected = folder ?: return
        val target = controller.mailbox ?: return
        val term = query
        var cursor = before
        var result: MailSummaryPage
        var reads = 0
        do {
            result = model.communication(owner) { mailSummaries(target, selected, term, cursor) }
            if (selected != folder || term != query) return
            cursor = result.before
            reads++
        } while (result.items.isEmpty() && cursor != null && reads < 8)
        val retained = if (before == null) emptyList() else page?.items.orEmpty()
        val updated = MailSummaryPage((retained + result.items).distinctBy(MailSummary::key), result.before)
        page = updated
        if (selected == MailFolder.Inbox && term.isEmpty()) controller.inbox = updated
    }

    LaunchedEffect(owner, refresh) {
        try {
            controller.mailbox = model.communication(owner) { ownedMailbox(owner) }
            controller.missing = false
        } catch (error: ApiFailure) {
            if (error.status == 404) {
                controller.revoke()
                resetList(null)
                controller.missing = true
            } else if (controller.mailbox == null || !error.retryable) fail(error)
        } catch (error: Exception) {
            if (controller.mailbox == null || error !is java.io.IOException) fail(error)
        }
    }

    LaunchedEffect(folder, query, mailbox, refresh) {
        if (folder == null || mailbox == null) return@LaunchedEffect
        if (folder == MailFolder.Inbox && query.isBlank()) page = controller.inbox
        if (query.isNotBlank()) delay(300)
        loading = true
        try {
            readPage()
            failure = false
        } catch (error: Exception) {
            if (page == null || error !is java.io.IOException) fail(error)
        } finally {
            loading = false
        }
    }

    LaunchedEffect(recipient, mailbox) {
        if (recipient != null && mailbox != null && controller.editing == null) {
            controller.editing = MailEditing(draft = MailDraft(to = recipient))
            onRecipientConsumed()
        }
    }

    LaunchedEffect(editing, refresh) {
        if (editing == null || mailbox == null) return@LaunchedEffect
        try {
            controller.sending = model.communication(owner) { mailSenders() }
        } catch (error: Exception) {
            if (controller.sending == null || error !is java.io.IOException) fail(error)
        }
    }

    LaunchedEffect(readerKey, mailbox, readerRetry) {
        val key = readerKey ?: return@LaunchedEffect
        val target = mailbox ?: return@LaunchedEffect
        try {
            val exact = model.communication(owner) { exactEmail(target, key) }
            if (readerKey != key) return@LaunchedEffect
            if (exact.delivery is MailDelivery.Draft) {
                controller.editing = MailEditing(exact)
                closeReader()
                return@LaunchedEffect
            }
            reader = exact
            thread = listOf(exact)
            if (!exact.read) {
                try {
                    val updated = model.communication(owner) { readEmail(target, exact) }
                    if (readerKey != key) return@LaunchedEffect
                    reader = updated
                    thread = listOf(updated)
                    page = page?.let { current -> current.copy(items = current.items.map { if (it.key == key) it.copy(read = updated.read) else it }) }
                    controller.inbox = controller.inbox?.let { inbox ->
                        inbox.copy(items = inbox.items.map { if (it.key == key) it.copy(read = updated.read) else it })
                    }
                } catch (error: Exception) {
                    if (error is CancellationException || error is ApiFailure && error.isDefinitivePresentationClosure) throw error
                }
            }
            val related = model.communication(owner) { ownedEmails(target, thread = exact.thread) }
            if (readerKey != key) return@LaunchedEffect
            thread = listOf(requireNotNull(reader)) + related.items.filter { it.key != key }
            threadBefore = related.before
        } catch (error: Exception) {
            if (reader == null || error !is java.io.IOException) failReader(key, error)
        }
    }

    BackHandler { back() }

    if (editing != null && mailbox != null) {
        val savedDraft = editing.saved?.delivery as? MailDelivery.Draft
        val locked = editing.pendingSubmission || savedDraft?.stage?.let { it != DraftStage.editing } == true
        val senders = controller.sending?.senders
        val sender = senders?.singleOrNull { it.id == editing.value.senderId }
        var chooseSender by remember(editing) { mutableStateOf(false) }
        var discard by remember(editing) { mutableStateOf(false) }
        var extraRecipients by retain(editing) { mutableStateOf(editing.value.cc.isNotBlank() || editing.value.bcc.isNotBlank()) }
        val canEdit = !locked && editing.saving == null && !action && editing.outcome == null
        fun save(send: Boolean) {
            if (action) return
            val captured = editing.saving ?: editing.value
            editing.saving = captured
            failure = false
            action = true
            scope.launch {
                try {
                    val saved = model.communication(owner) { saveMailDraft(mailbox, editing.saved, editing.creationId, captured) }
                    editing.saved = saved
                    editing.saving = null
                    if (send) {
                        editing.pendingSubmission = true
                        val delivered = model.communication(owner) { submitMailDraft(mailbox, saved, inspect = false) }
                        editing.outcome = (delivered.delivery as MailDelivery.Outgoing).status
                        if (editing.outcome == EmailSendStatus.accepted) closeEditor()
                    } else closeEditor()
                } catch (error: Exception) {
                    if (error is ApiFailure && error.status in setOf(400, 422) && !editing.pendingSubmission) {
                        editing.saving = null
                    }
                    fail(error)
                } finally {
                    action = false
                }
            }
        }

        LaunchedEffect(controller.sending, editing) {
            if (canEdit && editing.value.senderId.isEmpty() && editing.saved == null) {
                val ready = senders.orEmpty().filter { it.canSend }
                val receivedAt = editing.replyFrom
                val preferred = if (receivedAt != null) ready.singleOrNull { it.address.equals(receivedAt, ignoreCase = true) }
                    else ready.singleOrNull { it.id == controller.sending?.defaultId }
                if (preferred != null) editing.value = editing.value.copy(senderId = preferred.id)
            }
        }
        Column(Modifier.fillMaxSize().imePadding(), horizontalAlignment = Alignment.CenterHorizontally) {
            CommunicationTitle(R.string.comm_compose_email, ::back) {
                if (!locked && editing.outcome == null) IconButton(
                    onClick = { save(send = true) },
                    enabled = canEdit && sender?.canSend == true && editing.value.validForSave &&
                        listOf(editing.value.to, editing.value.cc, editing.value.bcc).any(String::isNotBlank) &&
                        editing.value.body.isNotBlank(),
                    modifier = Modifier.testTag("email-compose-send"),
                ) {
                    Icon(painterResource(R.drawable.ms_send), stringResource(R.string.comm_send))
                }
            }
            Column(Modifier.widthIn(max = 760.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                val canChooseSender = canEdit && !senders.isNullOrEmpty()
                ExposedDropdownMenuBox(chooseSender, onExpandedChange = { chooseSender = it && canChooseSender }) {
                    OutlinedTextField(
                        value = sender?.address.orEmpty(), onValueChange = {}, readOnly = true, singleLine = true,
                        enabled = canChooseSender, label = { Text(stringResource(R.string.comm_from)) },
                        trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(chooseSender) },
                        modifier = Modifier.fillMaxWidth().menuAnchor(ExposedDropdownMenuAnchorType.PrimaryNotEditable,
                            enabled = canChooseSender).testTag("email-sender-picker"),
                    )
                    ExposedDropdownMenu(expanded = chooseSender, onDismissRequest = { chooseSender = false },
                        modifier = Modifier.testTag("email-senders")) {
                        senders.orEmpty().forEach { candidate ->
                            DropdownMenuItem(text = { Text(candidate.address) }, onClick = {
                                editing.value = editing.value.copy(senderId = candidate.id)
                                chooseSender = false
                            })
                        }
                    }
                }
                if (senders?.none { it.canSend } == true) Text(stringResource(R.string.comm_no_mail_sender))
                if (editing.outcome != null) Text(stringResource(
                    if (editing.outcome == EmailSendStatus.failed) R.string.comm_email_failed else R.string.comm_email_unconfirmed))
                if (failure) Text(stringResource(R.string.comm_action_failed), color = MaterialTheme.colorScheme.error)
                OutlinedTextField(editing.value.to, { editing.value = editing.value.copy(to = it.take(8192)) },
                    Modifier.fillMaxWidth().testTag("email-compose-to"), enabled = canEdit, singleLine = true,
                    label = { Text(stringResource(R.string.comm_to)) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email))
                if (extraRecipients) {
                    OutlinedTextField(editing.value.cc, { editing.value = editing.value.copy(cc = it.take(8192)) },
                        Modifier.fillMaxWidth(), enabled = canEdit, singleLine = true,
                        label = { Text(stringResource(R.string.comm_cc)) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email))
                    OutlinedTextField(editing.value.bcc, { editing.value = editing.value.copy(bcc = it.take(8192)) },
                        Modifier.fillMaxWidth(), enabled = canEdit, singleLine = true,
                        label = { Text(stringResource(R.string.comm_bcc)) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email))
                } else if (canEdit) TextButton(onClick = { extraRecipients = true }) { Text(stringResource(R.string.comm_cc_bcc)) }
                OutlinedTextField(editing.value.subject, { editing.value = editing.value.copy(subject = it.take(512)) },
                    Modifier.fillMaxWidth().testTag("email-compose-subject"), enabled = canEdit, singleLine = true,
                    label = { Text(stringResource(R.string.comm_subject)) })
                OutlinedTextField(editing.value.body, { editing.value = editing.value.copy(body = it.take(16384)) },
                    Modifier.fillMaxWidth().testTag("email-compose-body"), enabled = canEdit, minLines = 7,
                    label = { Text(stringResource(R.string.comm_message)) })
                if (action) LinearProgressIndicator(Modifier.fillMaxWidth())
                if (!locked && editing.outcome == null) {
                    OutlinedButton(onClick = { save(send = false) },
                        enabled = !action && (editing.saving != null || editing.value.validForSave)) {
                        Text(stringResource(if (editing.saving == null) R.string.comm_save_draft else R.string.comm_retry_save))
                    }
                    if (editing.saving == null) TextButton(onClick = { discard = true }, enabled = !action) {
                        Text(stringResource(R.string.comm_discard_draft))
                    }
                } else {
                    if (editing.outcome == null) OutlinedButton(onClick = {
                        val saved = editing.saved ?: return@OutlinedButton
                        failure = false
                        action = true
                        scope.launch {
                            try {
                                val exact = model.communication(owner) { exactEmail(mailbox, saved.key) }
                                editing.saved = exact
                                val stage = (exact.delivery as? MailDelivery.Draft)?.stage
                                if (stage in setOf(DraftStage.submitting, DraftStage.scheduled, DraftStage.completed)) {
                                    val inspected = model.communication(owner) { submitMailDraft(mailbox, exact, inspect = true) }
                                    editing.outcome = (inspected.delivery as? MailDelivery.Outgoing)?.status
                                    if (editing.outcome == EmailSendStatus.accepted) closeEditor()
                                } else {
                                    // A still-editing read can race the original submission. Never replay Send here.
                                    failure = true
                                }
                            } catch (error: Exception) { fail(error) }
                            finally { action = false }
                        }
                    }, enabled = !action) { Text(stringResource(R.string.comm_check_send)) }
                    else TextButton(onClick = ::closeEditor) { Text(stringResource(R.string.comm_done)) }
                }
            }
        }
        if (discard) AlertDialog(onDismissRequest = { discard = false },
            title = { Text(stringResource(R.string.comm_discard_draft)) },
            confirmButton = {
                TextButton(onClick = {
                    discard = false
                    action = true
                    scope.launch {
                        try {
                            editing.saved?.let { saved -> model.communication(owner) { discardMailDraft(mailbox, saved) } }
                            closeEditor()
                        } catch (error: Exception) { fail(error) }
                        finally { action = false }
                    }
                }) { Text(stringResource(R.string.comm_discard)) }
            }, dismissButton = { TextButton(onClick = { discard = false }) { Text(stringResource(R.string.comm_cancel)) } })
        return
    }

    val readerPane: @Composable (Boolean) -> Unit = { showBack ->
        val selected = readerKey
        val exact = reader?.takeIf { it.key == selected }
        if (selected == null) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Text(stringResource(R.string.comm_select_email), style = MaterialTheme.typography.titleMedium)
            }
        } else Column(Modifier.fillMaxSize().testTag("email-reader")) {
            CommunicationTitle(R.string.comm_email, if (showBack) ::closeReader else null)
            if (readerFailure) CommunicationRetry { readerFailure = false; readerRetry++ }
            if (exact == null && !readerFailure) LinearProgressIndicator(Modifier.fillMaxWidth())
            LazyColumn(Modifier.weight(1f), state = readerListState, contentPadding = PaddingValues(16.dp)) {
                items(if (exact == null) emptyList() else thread, key = { it.key.id }) { email ->
                    Text(email.subject.ifBlank { stringResource(R.string.comm_no_subject) }, style = MaterialTheme.typography.titleLarge)
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        val photo = displayedPhoto(email.contactPhotoAddress)
                        NativeAvatar(emailCorrespondent(email.correspondent), photo, 32.dp,
                            if (photo != null) "email-photo-${email.key.id}" else "email-initial-${email.key.id}")
                        Text(email.correspondent, style = MaterialTheme.typography.titleSmall)
                    }
                    Text(relative(Instant.ofEpochMilli(email.recordedAtMillis).toString()), style = MaterialTheme.typography.labelMedium)
                    Text(email.body, Modifier.padding(vertical = 12.dp))
                    if (email.delivery !is MailDelivery.Draft) {
                        TextButton(onClick = { if (readerKey == selected) controller.editing = email.replyDraft(all = false) }) {
                            Text(stringResource(R.string.comm_reply))
                        }
                        if (email.replyTo.size > 1 || email.replyCc.isNotEmpty()) {
                            TextButton(onClick = { if (readerKey == selected) controller.editing = email.replyDraft(all = true) }) {
                                Text(stringResource(R.string.comm_reply_all))
                            }
                        }
                    }
                    HorizontalDivider()
                }
                if (threadBefore != null && thread.size < 80 && exact != null && mailbox != null) item {
                    TextButton(enabled = !readerBusy, onClick = {
                        readerBusy = true
                        scope.launch {
                            try {
                                val next = model.communication(owner) { ownedEmails(mailbox, thread = exact.thread, before = threadBefore) }
                                if (readerKey == exact.key) {
                                    thread = (thread + next.items).distinctBy(OwnedEmail::key)
                                    threadBefore = next.before
                                }
                            } catch (error: Exception) { failReader(selected, error) }
                            finally { readerBusy = false }
                        }
                    }) { Text(stringResource(R.string.comm_more)) }
                }
            }
            fun move(target: MailFolder) {
                if (mailbox == null || exact == null || readerKey != exact.key || readerBusy) return
                readerBusy = true
                scope.launch {
                    try {
                        model.communication(owner) { moveEmail(mailbox, exact, target) }
                        controller.inbox = controller.inbox?.let { inbox -> inbox.copy(items = inbox.items.filter { it.key != exact.key }) }
                        page = page?.let { list -> list.copy(items = list.items.filter { it.key != exact.key }) }
                        if (readerKey == exact.key) closeReader()
                        refresh++
                    } catch (error: Exception) { failReader(selected, error) }
                    finally { readerBusy = false }
                }
            }
            if (exact != null) FlexibleBottomAppBar(modifier = Modifier.testTag("email-detail-actions"),
                windowInsets = WindowInsets(0, 0, 0, 0)) {
                IconButton(onClick = { move(MailFolder.Trash) }, enabled = !readerBusy && exact.folder != MailFolder.Trash) {
                    Icon(painterResource(R.drawable.ms_delete), stringResource(R.string.comm_deleted))
                }
                Box {
                    IconButton(onClick = { moving = true }, enabled = !readerBusy && exact.delivery !is MailDelivery.Draft) {
                        Icon(painterResource(R.drawable.ms_folder_open), stringResource(R.string.comm_move))
                    }
                    DropdownMenu(expanded = moving, onDismissRequest = { moving = false }) {
                        MailFolder.entries.filter { it != exact.folder && it != MailFolder.Drafts && it != MailFolder.Sent }.forEach {
                            DropdownMenuItem(text = { Text(stringResource(it.label)) }, onClick = { moving = false; move(it) })
                        }
                    }
                }
            }
        }
    }

    val inboxPane: @Composable () -> Unit = {
        val scroll = key(folder) { TopAppBarDefaults.exitUntilCollapsedScrollBehavior() }
        Column(Modifier.fillMaxSize().nestedScroll(scroll.nestedScrollConnection)) {
            CommunicationTitle(folder?.label ?: R.string.comm_mailboxes, { if (folder == null) onBack() else resetList(null) }, scroll) {
                if (mailbox != null) CommunicationComposeButton(stringResource(R.string.comm_compose_email),
                    { controller.editing = MailEditing() }, Modifier.testTag("email-compose"))
            }
            if (controller.missing && mailbox == null) {
                Text(stringResource(R.string.comm_no_mailbox), Modifier.padding(16.dp))
                Button(modifier = Modifier.padding(horizontal = 16.dp), enabled = !action, onClick = {
                    action = true
                    scope.launch {
                        try {
                            controller.mailbox = model.communication(owner) { ownedMailbox(owner, create = true) }
                            controller.missing = false
                            resetList(MailFolder.Inbox)
                        } catch (error: Exception) { fail(error) }
                        finally { action = false }
                    }
                }) { Text(stringResource(R.string.comm_open_mailbox)) }
            }
            if (failure && (mailbox == null || folder == null)) CommunicationRetry { failure = false; refresh++ }
            if (mailbox == null) return@Column
            if (folder == null) {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
                    MailFolder.entries.forEachIndexed { index, destination ->
                        ListItem(onClick = { resetList(destination) },
                            leadingContent = { Icon(painterResource(when (destination) {
                                MailFolder.Inbox -> R.drawable.ms_inbox
                                MailFolder.Archive -> R.drawable.ms_archive
                                MailFolder.Sent -> R.drawable.ms_outbox
                                MailFolder.Drafts -> R.drawable.ms_draft
                                MailFolder.Junk -> R.drawable.ms_report
                                MailFolder.Trash -> R.drawable.ms_delete
                            }), null) },
                            trailingContent = { Icon(painterResource(R.drawable.ms_chevron_right), null) }) {
                            Text(stringResource(destination.label))
                        }
                        if (index < MailFolder.entries.lastIndex) HorizontalDivider(Modifier.padding(start = 56.dp, end = 16.dp))
                    }
                }
                return@Column
            }
            key(folder) {
                DisposableEffect(inboxListState) {
                    inboxMounted = true
                    onDispose { inboxMounted = false }
                }
                NativeSearch(searchField, "communication-search", search = search, scope = scope) { dismissSearch ->
                    if (failure) CommunicationRetry { failure = false; refresh++ }
                    if (loading && page == null) LinearProgressIndicator(Modifier.fillMaxWidth())
                    val rows = page?.items.orEmpty()
                    LazyColumn(Modifier.testTag("email-inbox-list"), state = inboxListState) {
                        if (page?.let { it.items.isEmpty() && it.before == null } == true) item {
                            Text(stringResource(R.string.comm_no_email), Modifier.padding(16.dp))
                        }
                        itemsIndexed(rows, key = { _, it -> it.key.id }) { index, email ->
                            val scheme = MaterialTheme.colorScheme
                            val readState = localized(if (email.read) "Read" else "Unread")
                            ListItem(selected = email.key == readerKey, onClick = { dismissSearch(); readerKey = email.key },
                                supportingContent = {
                                    Text(email.snippet, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                },
                                overlineContent = {
                                    Text(emailCorrespondent(email.correspondent), maxLines = 1, overflow = TextOverflow.Ellipsis,
                                        style = if (email.read) MaterialTheme.typography.labelMedium else MaterialTheme.typography.labelMediumEmphasized)
                                },
                                leadingContent = {
                                    val photo = displayedPhoto(email.contactPhotoAddress)
                                    NativeAvatar(emailCorrespondent(email.correspondent).ifBlank { email.subject }, photo, 44.dp,
                                        if (photo != null) "email-photo-${email.key.id}" else "email-initial-${email.key.id}")
                                },
                                trailingContent = {
                                    Column(horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                        Text(relative(Instant.ofEpochMilli(email.dateMillis).toString()), style = MaterialTheme.typography.labelSmall)
                                        if (email.starred) Icon(painterResource(R.drawable.ms_star_filled), localized("Starred"),
                                            Modifier.size(18.dp), tint = scheme.tertiary)
                                    }
                                },
                                modifier = Modifier.fillMaxWidth().testTag("mail-${email.key.id}")
                                    .semantics { stateDescription = readState }) {
                                Text(email.subject.ifBlank { stringResource(R.string.comm_no_subject) }, maxLines = 1,
                                    overflow = TextOverflow.Ellipsis, style = if (email.read) MaterialTheme.typography.bodyLarge
                                    else MaterialTheme.typography.bodyLargeEmphasized)
                            }
                            if (index < rows.lastIndex) HorizontalDivider(Modifier.padding(start = 72.dp, end = 16.dp))
                        }
                        if (page?.before != null && (page?.items?.size ?: 0) < 200) item {
                            TextButton(enabled = !loading, onClick = {
                                val before = page?.before ?: return@TextButton
                                loading = true
                                scope.launch {
                                    try { readPage(before) }
                                    catch (error: Exception) { fail(error) }
                                    finally { loading = false }
                                }
                            }) { Text(stringResource(R.string.comm_more)) }
                        }
                    }
                }
            }
        }
    }
    // the Material directive follows the actual window and posture.
    // Mail folders/setup and the editor are single tasks. A selected folder has an inbox and a reader.
    if (folder != null && mailbox != null) NativeListDetail(readerKey != null, inboxPane, readerPane)
    else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        Box(Modifier.widthIn(max = 760.dp).fillMaxSize()) { inboxPane() }
    }
}

@Composable
internal fun CommunicationComposeButton(description: String, onClick: () -> Unit, modifier: Modifier = Modifier) {
    FilledIconButton(onClick = onClick, shapes = IconButtonDefaults.shapes(), modifier = modifier) {
        Icon(painterResource(R.drawable.ms_edit), description, Modifier.size(IconButtonDefaults.smallIconSize))
    }
}

@Composable
internal fun CommunicationTitle(title: Int, back: (() -> Unit)? = null,
    scrollBehavior: TopAppBarScrollBehavior? = null, actions: @Composable RowScope.() -> Unit = {}) =
    CommunicationTitle(stringResource(title), back, scrollBehavior, actions)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CommunicationTitle(title: String, back: (() -> Unit)? = null,
    scrollBehavior: TopAppBarScrollBehavior? = null, actions: @Composable RowScope.() -> Unit = {}) {
    // The owning shell already provides the status-bar inset. Use the actual
    // Material app bar's title, navigation and action layout.
    val text: @Composable () -> Unit = {
        Text(title, Modifier.semantics { heading() }, maxLines = 2, overflow = TextOverflow.Ellipsis)
    }
    val navigation: @Composable () -> Unit = {
        if (back != null) IconButton(onClick = back) {
            Icon(painterResource(R.drawable.ms_arrow_back), stringResource(R.string.comm_back))
        }
    }
    val insets = WindowInsets(0, 0, 0, 0)
    if (scrollBehavior != null) MediumFlexibleTopAppBar(title = text, navigationIcon = navigation,
        actions = actions, windowInsets = insets, scrollBehavior = scrollBehavior,
        modifier = Modifier.testTag("communication-list-bar"))
    else TopAppBar(title = text, navigationIcon = navigation, actions = actions, windowInsets = insets)
}

@Composable
internal fun CommunicationRetry(retry: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(R.string.comm_action_failed), Modifier.weight(1f), color = MaterialTheme.colorScheme.error)
        TextButton(onClick = retry) { Text(stringResource(R.string.comm_retry)) }
    }
}
