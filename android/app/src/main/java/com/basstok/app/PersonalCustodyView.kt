package com.basstok.app

import android.provider.DocumentsContract
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.basstok.app.api.*
import com.basstok.app.model.*
import java.io.File
import java.io.OutputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ImportedConversationsSheet(model: BasstokViewModel, scope: CustodyScope, close: () -> Unit) {
    var selection by remember(scope) { mutableStateOf<CustodySource.Conversation?>(null) }
    var after by remember(scope) { mutableStateOf<String?>(null) }
    var page by remember(scope) { mutableStateOf<ImportedConversations?>(null) }
    var reviewedSnapshot by remember(scope) { mutableStateOf<Pair<String, String>?>(null) }
    var unavailable by remember(scope) { mutableStateOf(false) }
    var refresh by remember(scope) { mutableIntStateOf(0) }
    LaunchedEffect(scope, after, refresh) {
        try {
            val account = model.custodyOutlet(scope)
            val loaded = account.api.importedConversations(after)
            account.requireCurrent()
            val snapshot = loaded.importId to loaded.sourceDigest
            if (after != null && snapshot != reviewedSnapshot) throw CustodyRevisionChanged()
            reviewedSnapshot = snapshot
            page = loaded
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            unavailable = true
        }
    }
    val selected = selection
    if (selected != null) {
        key(selected) {
            CustodyReviewSheet(model, scope, reviewedSource = { account ->
                val current = account.api.importedConversations(null)
                account.requireCurrent()
                if (current.importId != selected.importId || current.sourceDigest != selected.sourceDigest)
                    throw CustodyRevisionChanged()
                selected
            }, close = { selection = null },
                closeAfterOpening = close)
        }
        return
    }
    ModalBottomSheet(onDismissRequest = close) {
        CustodyHeading(localized("Imported conversations"))
        val current = page
        when {
            unavailable -> {
                ListItem(headlineContent = { Text(localized("Imported conversations are unavailable.")) })
                TextButton(onClick = { unavailable = false; after = null; refresh++ }) { Text(localized("Retry")) }
            }
            current == null -> LinearProgressIndicator(Modifier.fillMaxWidth())
            else -> LazyColumn(Modifier.testTag("imported-conversations")) {
                items(current.items, key = { it.id }) { conversation ->
                    AccountRow(conversation.title?.takeIf(String::isNotBlank) ?: localized("Conversation"),
                        localized("Messages: {0}", conversation.messageCount)) { selection = conversation }
                }
                if (current.items.isEmpty() && current.next == null)
                    item { ListItem(headlineContent = { Text(localized("No imported conversations")) }) }
                current.next?.let { next ->
                    item { TextButton(onClick = { page = null; after = next }) { Text(localized("Next")) } }
                }
                if (after != null)
                    item { TextButton(onClick = { page = null; after = null }) { Text(localized("First page")) } }
            }
        }
    }
}

@Composable
internal fun KeepContributionSheet(model: BasstokViewModel, scope: CustodyScope, story: String, reply: String?, close: () -> Unit) {
    CustodyReviewSheet(model, scope, reviewedSource = { model.custodyContribution(it, story, reply) },
        close = close, closeAfterOpening = close)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CustodyReviewSheet(
    model: BasstokViewModel, scope: CustodyScope, reviewedSource: suspend (CustodyAccount) -> CustodySource,
    close: () -> Unit, closeAfterOpening: () -> Unit,
) {
    var source by remember { mutableStateOf<CustodySource?>(null) }
    var outlet by remember { mutableStateOf<CustodyAccount?>(null) }
    val choices = remember { mutableStateListOf<CustodyAccount>() }
    var review by remember { mutableStateOf<CustodyReview?>(null) }
    var result by remember { mutableStateOf<CustodyCopy?>(null) }
    var busy by remember { mutableStateOf(false) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var signInVisible by remember(scope) { mutableStateOf(false) }
    var signInJob by remember(scope) { mutableStateOf<Job?>(null) }
    var signInAttempt by remember(scope) { mutableStateOf<CustodyEmailSignIn?>(null) }
    val ui = rememberCoroutineScope()
    LaunchedEffect(scope) {
        try {
            val from = model.custodyOutlet(scope)
            source = reviewedSource(from)
            outlet = from
            model.custodyDestinations(from) { choices.add(it) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            error = localized("The selected source could not be opened.")
        } finally {
            loading = false
        }
    }
    LaunchedEffect(scope, review) {
        model.savedCustodySessionChanges().collect {
            for (choice in choices.toList()) if (!choice.isCurrent()) choices.remove(choice)
            val checked = review
            if (checked != null && (!checked.outlet.isCurrent() || !checked.destination.isCurrent())) {
                review = null
                result = null
                error = localized("Sign in to both Accounts and review the copy again.")
            }
        }
    }

    fun runCheck(operation: suspend () -> CustodyCopy) {
        if (busy) return
        busy = true
        error = null
        ui.launch {
            try {
                result = operation()
            } catch (cancelled: CancellationException) {
                review = null
                result = null
                throw cancelled
            } catch (failure: Exception) {
                error = when {
                    failure is CustodyRevisionChanged || failure is ApiFailure && failure.status == 409 ->
                        localized("The selected source changed. Open it again to review.")
                    failure is CustodySessionChanged || failure is ApiFailure && failure.status == 401 ->
                        localized("Sign in to both Accounts and review the copy again.")
                    else -> localized("The personal copy could not be confirmed.")
                }
                if (result is CustodyCopy.Unconfirmed) result = null
                review = null
            } finally {
                busy = false
            }
        }
    }

    ModalBottomSheet(onDismissRequest = close) {
        val selected = source
        val from = outlet
        val ready = review
        val copy = result
        CustodyHeading(localized("Keep a personal copy"))
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        Column(Modifier.verticalScroll(rememberScrollState()).testTag("personal-custody-review")) {
            error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(16.dp)) }
            if (selected != null && from != null) {
                ListItem(headlineContent = { Text(selected.title?.takeIf(String::isNotBlank) ?: when (selected) {
                    is CustodySource.Conversation -> localized("Conversation")
                    is CustodySource.Contribution -> localized(if (selected.replyId == null) "Story" else "Reply")
                }) }, supportingContent = { Text(when (selected) {
                    is CustodySource.Conversation -> localized("Messages: {0}", selected.messageCount)
                    is CustodySource.Contribution -> selected.excerpt
                }, maxLines = 4, overflow = TextOverflow.Ellipsis) })
                ListItem(headlineContent = { Text(localized("From {0}", from.name)) })
                if (ready == null) {
                    if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
                    choices.forEach { destination ->
                        AccountRow(destination.name, destination.origin) {
                            signInJob?.cancel()
                            model.cancelCustodyEmailSignIn(signInAttempt)
                            signInVisible = false
                            review = CustodyReview(from, destination, selected)
                            result = null
                            error = null
                        }
                    }
                    if (!loading && !signInVisible) TextButton(
                        onClick = { signInVisible = true; error = null },
                        modifier = Modifier.testTag("custody-destination-sign-in"),
                    ) { Text(localized("Sign in to another Account")) }
                    if (signInVisible) CustodyDestinationSignIn(
                        attempt = signInAttempt, sending = signInJob?.isActive == true,
                        cancel = {
                            signInJob?.cancel()
                            model.cancelCustodyEmailSignIn(signInAttempt)
                            signInAttempt = null
                            signInVisible = false
                        },
                        request = { address, email ->
                            if (signInJob?.isActive != true) signInJob = ui.launch {
                                error = null
                                try {
                                    val attempt = model.requestCustodyEmailSignIn(scope, from, address, email)
                                    signInAttempt = attempt
                                    val destination = model.awaitCustodySignIn(attempt)
                                    if (destination == null) {
                                        error = localized("This sign-in link has expired. Request a new one.")
                                    } else {
                                        val currentSource = reviewedSource(from)
                                        from.requireCurrent()
                                        destination.requireCurrent()
                                        source = currentSource
                                        choices.removeAll { it.owner.accountId == destination.owner.accountId }
                                        choices.add(destination)
                                        result = null
                                        review = CustodyReview(from, destination, currentSource)
                                        signInVisible = false
                                    }
                                } catch (cancelled: CancellationException) {
                                    throw cancelled
                                } catch (_: CustodyRevisionChanged) {
                                    error = localized("The selected source changed. Open it again to review.")
                                } catch (_: Exception) {
                                    error = localized("Couldn’t sign in to that personal Account. Try again.")
                                } finally {
                                    signInAttempt = null
                                    signInJob = null
                                }
                            }
                        },
                        openLink = { link -> ui.launch { model.acceptCustodyEmailSignIn(link) } },
                    )
                } else {
                    ListItem(headlineContent = { Text(localized("To {0}", ready.destination.name)) },
                        supportingContent = { Text(ready.destination.origin) })
                    when (copy) {
                        is CustodyCopy.Conversation -> {
                            ListItem(headlineContent = { Text(localized("Copy saved")) })
                            Button(modifier = Modifier.padding(16.dp), onClick = {
                                model.openCustodyChat(ready, copy.id)
                                closeAfterOpening()
                            }) { Text(localized("Open conversation")) }
                        }
                        is CustodyCopy.Contribution -> {
                            ListItem(headlineContent = { Text(localized("Copy saved")) },
                                supportingContent = { Text(localized("Attachments copied: {0}", copy.archive.attachments.size)) })
                            SavedContributionBody(copy.archive, ready.destination, requireCurrent = ready::requireCurrent)
                        }
                        is CustodyCopy.Unconfirmed -> TextButton(modifier = Modifier.padding(16.dp), enabled = !busy,
                            onClick = { runCheck { ready.inspect(copy.id) } }) { Text(localized("Check for the copy")) }
                        else -> {
                            if (copy == CustodyCopy.Missing)
                                Text(localized("No copy was found. Review before trying again."), Modifier.padding(16.dp))
                            Text(localized(if (selected is CustodySource.Conversation)
                                "The server can read this imported history."
                            else "Attachments are copied when the outlet can verify your upload for this contribution."),
                                Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
                            Button(modifier = Modifier.padding(16.dp).testTag("confirm-personal-copy"),
                                enabled = !busy, onClick = { runCheck { ready.confirm() } }) { Text(localized("Keep copy")) }
                            TextButton(enabled = !busy, onClick = { review = null; result = null }) {
                                Text(localized("Choose another Account"))
                            }
                        }
                    }
                }
            }
            TextButton(onClick = close, modifier = Modifier.padding(horizontal = 16.dp).testTag("close-personal-custody")) {
                Text(localized("Done"))
            }
        }
    }
}

@Composable
private fun CustodyDestinationSignIn(
    attempt: CustodyEmailSignIn?, sending: Boolean, cancel: () -> Unit,
    request: (String, String) -> Unit, openLink: (EmailSignInLink) -> Unit,
) {
    var address by remember { mutableStateOf("") }
    var email by remember { mutableStateOf("") }
    var pastedLink by remember(attempt) { mutableStateOf("") }
    Column(Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        if (attempt == null) {
            OutlinedTextField(address, { address = it.take(2048) }, modifier = Modifier.fillMaxWidth().testTag("custody-destination-address"),
                label = { Text(localized("Account address")) }, singleLine = true, enabled = !sending,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
            OutlinedTextField(email, { email = it.take(254) }, modifier = Modifier.fillMaxWidth().testTag("custody-destination-email"),
                label = { Text(localized("Email address")) }, singleLine = true, enabled = !sending,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email))
            Button(onClick = { request(address, email) }, enabled = !sending && address.isNotBlank() && email.isNotBlank(),
                modifier = Modifier.testTag("custody-destination-request")) {
                Text(localized("Email a sign-in link"))
            }
        } else {
            Text(localized("Open or paste the sign-in link from your email to return to the copy."))
            OutlinedTextField(pastedLink, { pastedLink = it.take(2048) }, modifier = Modifier.fillMaxWidth().testTag("custody-destination-link"),
                label = { Text(localized("Sign-in link from your email")) }, singleLine = true,
                visualTransformation = PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password))
            val link = EmailSignInLink.parse(pastedLink.trim())?.takeIf { it.origin == attempt.email.origin }
            Button(onClick = { link?.let(openLink); pastedLink = "" }, enabled = link != null,
                modifier = Modifier.testTag("custody-destination-complete")) { Text(localized("Sign in")) }
        }
        TextButton(onClick = cancel) { Text(localized("Cancel")) }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SavedContributionsSheet(model: BasstokViewModel, scope: CustodyScope, close: () -> Unit) {
    var account by remember(scope) { mutableStateOf<CustodyAccount?>(null) }
    var selected by remember(scope) { mutableStateOf<SavedContribution?>(null) }
    var after by remember(scope) { mutableStateOf<String?>(null) }
    var page by remember(scope) { mutableStateOf<ContributionArchives?>(null) }
    var error by remember(scope) { mutableStateOf(false) }
    var refresh by remember(scope) { mutableIntStateOf(0) }
    val ui = rememberCoroutineScope()
    val reads = remember(scope) { Mutex() }
    LaunchedEffect(scope, after, refresh) {
        try {
            val current = account ?: model.custodyOutlet(scope)
            val result = current.api.contributionArchives(after)
            current.requireCurrent()
            account = current
            page = result
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            error = true
        }
    }
    ModalBottomSheet(onDismissRequest = { if (selected == null) close() else selected = null }) {
        CustodyHeading(localized("Saved contributions"))
        val current = account
        val archive = selected
        val listed = page
        when {
            error -> {
                ListItem(headlineContent = { Text(localized("Saved contributions are unavailable.")) })
                TextButton(onClick = { error = false; refresh++ }) { Text(localized("Retry")) }
            }
            archive != null && current != null -> Column(Modifier.verticalScroll(rememberScrollState())) {
                TextButton(onClick = { selected = null }) { Text(localized("Back")) }
                SavedContributionBody(archive, current)
            }
            listed == null || current == null -> LinearProgressIndicator(Modifier.fillMaxWidth())
            else -> LazyColumn {
                items(listed.items, key = { it }) { id ->
                    var summary by remember(id) { mutableStateOf<String?>(null) }
                    LaunchedEffect(id, current) {
                        try {
                            val copy = reads.withLock {
                                current.requireCurrent()
                                current.api.readSavedContribution(id, scope.owner)
                            }
                            current.requireCurrent()
                            summary = copy.title?.takeIf(String::isNotBlank) ?: contributionExcerpt(copy.body)
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (_: Exception) {
                            // The exact row can be selected again.
                        }
                    }
                    AccountRow(summary?.takeIf(String::isNotBlank) ?: localized("Saved contribution")) {
                        ui.launch {
                            try {
                                val copy = reads.withLock { current.api.readSavedContribution(id, scope.owner) }
                                current.requireCurrent()
                                selected = copy
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (_: Exception) {
                                error = true
                            }
                        }
                    }
                }
                if (listed.items.isEmpty() && listed.next == null)
                    item { ListItem(headlineContent = { Text(localized("No saved contributions")) }) }
                listed.next?.let { next ->
                    item { TextButton(onClick = { page = null; after = next }) { Text(localized("Next")) } }
                }
                if (after != null)
                    item { TextButton(onClick = { page = null; after = null }) { Text(localized("First page")) } }
            }
        }
    }
}

@Composable
private fun CustodyHeading(title: String) {
    Text(title, style = MaterialTheme.typography.titleLarge, modifier = Modifier.padding(16.dp))
}

@Composable
private fun SavedContributionBody(
    archive: SavedContribution, account: CustodyAccount, requireCurrent: suspend () -> Unit = account::requireCurrent,
) {
    SelectionContainer {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            archive.title?.takeIf(String::isNotBlank)?.let { Text(it, style = MaterialTheme.typography.titleMedium) }
            archive.coverLine?.takeIf(String::isNotBlank)?.let { Text(it) }
            Text(archive.body)
        }
    }
    archive.attachments.forEach { attachment ->
        key(archive.id, attachment.id) {
            CustodyAttachment(attachment, requireCurrent) { output ->
                account.api.copyCustodyAttachment(contributionAttachmentPath(archive, attachment), emptyMap(), attachment, output)
            }
        }
    }
}

@Composable
internal fun ImportedMessageAttachments(model: BasstokViewModel, owner: MemberIdentity, chat: Chat, message: Message) {
    if (chat.ownerAccountId != owner.accountId || chat.participantIdentities != listOf(owner)) return
    val fence = model.presentationAuthorityFence()
    fun requireSelected(id: String) {
        val current = model.state.value
        if (model.communicationOwner() != owner || model.presentationAuthorityFence() != fence ||
            current.selectedChat?.locator(owner.accountId) != chat.locator(owner.accountId) ||
            current.messages.none { it.id == message.id && id in it.assetIds }) throw CancellationException()
    }
    message.assetIds.forEach { id ->
        key(fence, chat.id, message.id, id) {
            var asset by remember { mutableStateOf<Asset?>(null) }
            var unavailable by remember { mutableStateOf(false) }
            LaunchedEffect(Unit) {
                try {
                    requireSelected(id)
                    val attachment = model.communication(owner) { importedMessageAttachment(chat.id, message.id, id) }
                    requireSelected(id)
                    asset = attachment
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    unavailable = true
                }
            }
            val attachment = asset
            if (attachment != null) CustodyAttachment(attachment, { requireSelected(id) }) { output ->
                model.communication(owner) {
                    copyCustodyAttachment(importedMessageAttachmentPath(id),
                        importedMessageAttachmentQuery(chat.id, message.id), attachment, output)
                }
            }
            else if (unavailable) Text(localized("Attachment unavailable"))
        }
    }
}

@Composable
private fun CustodyAttachment(
    attachment: Asset,
    requireCurrent: suspend () -> Unit,
    fetch: suspend (() -> OutputStream) -> Unit,
) {
    val context = LocalContext.current
    val resolver = context.contentResolver
    val ui = rememberCoroutineScope()
    val currentCheck by rememberUpdatedState(requireCurrent)
    val currentFetch by rememberUpdatedState(fetch)
    var saving by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(attachment.mediaType)) { uri ->
        if (uri != null && !saving) ui.launch {
            saving = true
            failed = false
            val checkSelection = currentCheck
            val download = currentFetch
            var saved = false
            try {
                checkSelection()
                withContext(Dispatchers.IO) {
                    // Verify the private bytes before writing to the selected document provider.
                    val staged = File.createTempFile("custody-", ".part", context.cacheDir)
                    try {
                        staged.inputStream().use { source ->
                            staged.outputStream().use { pending ->
                                check(staged.delete())
                                withContext(Dispatchers.Main.immediate) { download { pending } }
                            }
                            withContext(Dispatchers.Main.immediate) { checkSelection() }
                            requireNotNull(resolver.openOutputStream(uri)).use { target ->
                                val buffer = ByteArray(64 * 1024)
                                while (true) {
                                    currentCoroutineContext().ensureActive()
                                    val count = source.read(buffer)
                                    if (count < 0) break
                                    target.write(buffer, 0, count)
                                }
                            }
                        }
                    } finally {
                        staged.delete()
                    }
                }
                checkSelection()
                saved = true
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                failed = true
            } finally {
                if (!saved) withContext(NonCancellable + Dispatchers.IO) {
                    runCatching { DocumentsContract.deleteDocument(resolver, uri) }
                    Unit
                }
                saving = false
            }
        }
    }
    ListItem(headlineContent = { Text(attachment.name) },
        supportingContent = if (failed) ({ Text(localized("The attachment could not be saved.")) }) else null,
        trailingContent = {
            TextButton(onClick = { picker.launch(attachment.name) }, enabled = !saving) { Text(localized("Save")) }
        })
}
