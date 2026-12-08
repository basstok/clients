package com.basstok.app

import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.basstok.app.api.*
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID

// The Phone controller retains one unsent or uncertain workspace per private
// service within its exact current Account/Member authority. It never owns a Chat.
internal class PrivatePhoneDraft(val kind: PrivatePhoneHistory, number: String?) {
    var address by mutableStateOf(number.orEmpty())
    var content by mutableStateOf("")
    var pages by mutableStateOf<List<FaxPageInput>>(emptyList())
    var pageIndex by mutableIntStateOf(0)
    var sending by mutableStateOf(false)
    var tried by mutableStateOf(false)
    var failure by mutableStateOf(false)
    var attempt by mutableStateOf(UUID.randomUUID())
    var attemptedFaxSender by mutableStateOf<PrivatePhoneSender?>(null)
    fun revoke() {
        address = ""; content = ""; pages = emptyList(); pageIndex = 0; attemptedFaxSender = null
    }
}

@Composable
internal fun PrivatePhoneComposer(
    model: BasstokViewModel, owner: MemberIdentity, draft: PrivatePhoneDraft,
    completed: (PrivatePhoneReceipt) -> Unit, close: () -> Unit,
) {
    val kind = draft.kind
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val fence = model.presentationAuthorityFence()
    var sender by remember(draft, fence) { mutableStateOf<PrivatePhoneSender?>(null) }
    var preview by remember(draft) { mutableStateOf<android.graphics.Bitmap?>(null) }
    var refresh by remember(draft) { mutableIntStateOf(0) }
    fun closeIfIdle() { if (!draft.sending) close() }
    fun current() = model.communicationOwner() == owner && fence == model.presentationAuthorityFence()
    fun fail(error: Exception) {
        if (error is CancellationException) throw error
        if (error is ApiFailure && (error.status == 401 || error.isDefinitivePresentationClosure)) {
            sender = null
            draft.revoke()
            preview = null
        }
        draft.failure = true
    }
    LaunchedEffect(draft, fence, refresh) {
        sender = null // A retained draft is not current service availability.
        try {
            val selected = model.communication(owner) { privatePhoneSender(kind) }
            if (!current()) return@LaunchedEffect
            sender = selected
            if (!draft.tried) draft.failure = false
        }
        catch (error: Exception) { fail(error) }
    }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null && !draft.sending && !draft.tried && current()) {
            draft.sending = true
            draft.failure = false
            scope.launch {
                try {
                    val document = FaxDocument.prepare(context, uri)
                    if (current()) { draft.pages = document; draft.pageIndex = 0 }
                } catch (error: Exception) { fail(error) }
                finally { draft.sending = false }
            }
        }
    }
    LaunchedEffect(draft, draft.pages, draft.pageIndex) {
        preview = draft.pages.getOrNull(draft.pageIndex)?.let { page ->
            withContext(Dispatchers.Default) {
                val width = 320
                val height = maxOf(1, (page.height * width * (if (page.resolution == FaxResolution.standard) 2 else 1)) / page.width)
                val pixels = IntArray(width * height) { i ->
                    if (page.black(i % width * page.width / width, i / width * page.height / height))
                        android.graphics.Color.BLACK else android.graphics.Color.WHITE
                }
                android.graphics.Bitmap.createBitmap(pixels, width, height, android.graphics.Bitmap.Config.ARGB_8888)
            }
        }
    }
    BackHandler { closeIfIdle() }
    Column(Modifier.fillMaxSize()) {
        CommunicationTitle(if (kind == PrivatePhoneHistory.Texts) R.string.comm_new_text else R.string.comm_send_fax, ::closeIfIdle)
        Column(Modifier.fillMaxSize().imePadding().verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            val displayedSender = if (kind == PrivatePhoneHistory.Faxes && draft.tried) draft.attemptedFaxSender else sender
            Text(displayedSender?.address ?: stringResource(R.string.comm_no_phone_sender))
            OutlinedTextField(draft.address, { draft.address = it.take(32) }, Modifier.fillMaxWidth().testTag("private-phone-address"),
                enabled = !draft.sending && !draft.tried, singleLine = true,
                label = { Text(stringResource(R.string.comm_to)) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone))
            PhoneContactButton(model.sessionEpoch, enabled = !draft.sending && !draft.tried) { if (current()) draft.address = it }
            when (kind) {
                PrivatePhoneHistory.Texts -> OutlinedTextField(draft.content, { draft.content = it.take(1600) }, Modifier.fillMaxWidth().testTag("private-phone-text"),
                    enabled = !draft.sending && !draft.tried, minLines = 4, label = { Text(stringResource(R.string.comm_message)) })
                PrivatePhoneHistory.Faxes -> {
                    OutlinedButton(onClick = { pick.launch(arrayOf("application/pdf")) }, enabled = !draft.sending && !draft.tried) {
                        Text(stringResource(R.string.comm_choose_pdf))
                    }
                    preview?.let {
                        Image(it.asImageBitmap(), stringResource(R.string.comm_document_preview), Modifier.fillMaxWidth().heightIn(max = 260.dp))
                        TextButton(onClick = { draft.pageIndex = (draft.pageIndex + 1) % draft.pages.size }, enabled = draft.pages.size > 1) {
                            Text(stringResource(R.string.comm_page_count, draft.pageIndex + 1, draft.pages.size))
                        }
                    }
                }
            }
            if (draft.failure) CommunicationRetry { refresh++ }
            if (draft.sending) LinearProgressIndicator(Modifier.fillMaxWidth())
            val number = pickedPhoneNumber(draft.address)?.takeIf(::validPhoneNumber)
            if (!draft.tried) Button(enabled = !draft.sending && number != null && sender != null &&
                (if (kind == PrivatePhoneHistory.Texts) draft.content.isNotBlank() else draft.pages.isNotEmpty()),
                modifier = Modifier.testTag("private-phone-send"), onClick = {
                    val target = number ?: return@Button
                    val confirmedSender = displayedSender ?: return@Button
                    if (!current()) return@Button
                    val body = draft.content
                    val document = draft.pages
                    val request = draft.attempt
                    if (kind == PrivatePhoneHistory.Faxes) draft.attemptedFaxSender = confirmedSender
                    draft.sending = true
                    draft.tried = true
                    draft.failure = false
                    scope.launch {
                        try {
                            val result = model.communication(owner) {
                                when (kind) {
                                    PrivatePhoneHistory.Texts -> sendOwnedText(owner, request, target, body)
                                    PrivatePhoneHistory.Faxes -> sendOwnedFax(owner, request,
                                        FaxSendInput(null, target, document, confirmedSender.assignedFaxNumber))
                                }
                            }
                            if (current()) completed(result)
                        } catch (error: Exception) {
                            fail(error)
                            if (error is ApiFailure && error.status in setOf(400, 422)) {
                                draft.attemptedFaxSender = null
                                draft.tried = false; draft.attempt = UUID.randomUUID()
                            }
                        } finally { draft.sending = false }
                    }
                }) { Text(stringResource(if (kind == PrivatePhoneHistory.Texts) R.string.comm_send else R.string.comm_send_fax)) }
            if (draft.tried && !draft.sending) Text(stringResource(R.string.comm_phone_send_unconfirmed))
        }
    }
}

private fun PrivatePhoneReceipt.directionLabel(): String = localized(when (this) {
    is PrivatePhoneReceipt.Text -> if (direction == PhoneCallDirection.incoming) "Incoming SMS" else "Outgoing SMS"
    is PrivatePhoneReceipt.Fax -> if (direction == PhoneCallDirection.incoming) "Incoming fax" else "Outgoing fax"
})

@Composable
internal fun PhoneServiceRow(item: PrivatePhoneReceipt, contact: PhoneContactDisplay? = null, onClick: (() -> Unit)?) {
    val detail = onClick == null
    val scheme = MaterialTheme.colorScheme
    val sms = item is PrivatePhoneReceipt.Text
    val known = contact?.takeIf { it.label.number == item.identity }
    val headline: @Composable () -> Unit = { Text(known?.label?.name ?: item.identity,
        maxLines = if (detail) 3 else 1, overflow = TextOverflow.Ellipsis) }
    val support: @Composable () -> Unit = {
            val body = when (item) {
                is PrivatePhoneReceipt.Text -> item.sms.text
                is PrivatePhoneReceipt.Fax -> localized("Pages: {0}", item.fax.pages)
            }
            if (detail) Column {
                if (known != null) Text(item.identity)
                Text(item.directionLabel())
                Text(body)
                Text(stringResource(when (item.status) {
                    "received" -> R.string.comm_received
                    "accepted" -> R.string.comm_accepted
                    "sent" -> R.string.comm_sent
                    "delivered" -> R.string.comm_delivered
                    "failed" -> R.string.comm_delivery_failed
                    else -> R.string.comm_phone_send_unconfirmed
                }))
            } else Text("${item.directionLabel()} · $body", maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
    val leading: @Composable () -> Unit = {
        PhoneActivityIdentity(painterResource(if (sms) R.drawable.ms_sms else R.drawable.ms_print), known,
            PhoneActivityRow.Service(item).key,
            if (sms) scheme.tertiaryContainer else scheme.secondaryContainer,
            if (sms) scheme.onTertiaryContainer else scheme.onSecondaryContainer)
    }
    val trailing: @Composable () -> Unit = { Text(relative(item.createdAt.toString()), style = MaterialTheme.typography.labelSmall) }
    if (onClick == null) ListItem(content = headline, supportingContent = support, leadingContent = leading, trailingContent = trailing)
    else ListItem(onClick = onClick,
        modifier = Modifier.fillMaxWidth().testTag("phone-${item.kind.wire}-${item.id}"),
        supportingContent = support, leadingContent = leading, trailingContent = trailing, content = headline)
}

@Composable
internal fun PrivatePhoneReceiptDetail(model: BasstokViewModel, owner: MemberIdentity,
    initial: PrivatePhoneReceipt, revision: Long, contact: PhoneContactDisplay? = null,
    invalidated: () -> Unit, close: () -> Unit) {
    val fence = model.presentationAuthorityFence()
    var exact by remember(owner, fence, initial.kind, initial.id) { mutableStateOf<PrivatePhoneReceipt?>(initial) }
    var verified by remember(owner, fence, initial.kind, initial.id) { mutableStateOf(false) }
    var loading by remember(owner, fence, initial.kind, initial.id) { mutableStateOf(true) }
    var failed by remember(owner, fence, initial.kind, initial.id) { mutableStateOf(false) }
    var showPdf by remember(owner, fence, initial.kind, initial.id) { mutableStateOf(false) }
    var retry by remember(owner, fence, initial.kind, initial.id) { mutableIntStateOf(0) }
    fun reject(error: Exception) {
        if (error is CancellationException) throw error
        if (error is ApiFailure && (error.status == 401 || error.isDefinitivePresentationClosure)) {
            exact = null; showPdf = false; verified = false; invalidated()
        }
        failed = true
    }
    LaunchedEffect(owner, fence, initial.kind, initial.id, retry, revision) {
        loading = true
        try {
            val returned = model.communication(owner) { exactPrivatePhoneReceipt(owner, initial.kind, initial.id) }
            if ((exact as? PrivatePhoneReceipt.Fax)?.document != (returned as? PrivatePhoneReceipt.Fax)?.document) showPdf = false
            exact = returned; verified = true; failed = false
        } catch (error: Exception) { reject(error) }
        finally { loading = false }
    }
    BackHandler { close() }
    Column(Modifier.fillMaxSize()) {
        CommunicationTitle(localized(if (initial.kind == PrivatePhoneHistory.Texts) "Text messages (SMS)" else "Fax"), close)
        if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (failed) CommunicationRetry { retry++ }
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState())) {
            exact?.let { item ->
                PhoneServiceRow(item, contact = contact, onClick = null)
                if (item is PrivatePhoneReceipt.Fax) {
                    TextButton({ showPdf = !showPdf }, enabled = verified && !loading,
                        modifier = Modifier.testTag("phone-fax-document")) {
                        Text(newsText(if (showPdf) R.string.news_media_close else R.string.news_media_pdf))
                    }
                    if (showPdf && verified) key(owner, fence, item.id, item.document.sha256) {
                        ScopedPdfPreview(item.document.sha256) {
                            try { model.communication(owner) { privateFaxPdf(item) } }
                            catch (error: Exception) { reject(error); throw error }
                        }
                    }
                }
            }
        }
    }
}
