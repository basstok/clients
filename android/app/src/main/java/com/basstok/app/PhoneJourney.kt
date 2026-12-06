package com.basstok.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.semantics.contentType
import androidx.compose.ui.semantics.semantics
import com.basstok.app.api.*
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

private enum class HistoryRead { Refresh, Retry, More }
private enum class LineRead { Loading, Ready, Failed }

internal class PhoneJourneyController {
    // This owner also drives automatic line/eligibility and visible recipient
    // reads. Contact directory phases may read the same private histories.
    // One shared read gate, not a lock around sends or cross-owner operations.
    private val memberReadLease = Mutex()
    val history = PhoneHistoryWindow(memberReadLease)
    val contacts = PhoneContactWindow(memberReadLease)
    suspend fun <T> readMember(model: BasstokViewModel, owner: MemberIdentity, fence: PresentationAuthorityFence,
        read: suspend () -> T): T = memberReadLease.withLock {
        fun requireCurrent() {
            if (model.communicationOwner() != owner || model.presentationAuthorityFence() != fence)
                throw CancellationException()
        }
        currentCoroutineContext().ensureActive()
        requireCurrent()
        val result = read()
        currentCoroutineContext().ensureActive()
        requireCurrent()
        result
    }
    var lines by mutableStateOf<List<CallingLine>?>(null)
    var callerId by mutableStateOf<SponsoredCallerId?>(null)
    private val drafts = mutableMapOf<PrivatePhoneHistory, PrivatePhoneDraft>()
    fun draft(kind: PrivatePhoneHistory): PrivatePhoneDraft =
        drafts.getOrPut(kind) { PrivatePhoneDraft(kind, null) }
    fun complete(draft: PrivatePhoneDraft) {
        if (drafts[draft.kind] === draft) drafts.remove(draft.kind)
    }
}


@Composable
internal fun PhoneJourney(
    model: BasstokViewModel, owner: MemberIdentity, controller: PhoneJourneyController,
    number: String, changeNumber: (String) -> Unit, initiallyKeypad: Boolean, managedCalling: Boolean,
    advertisedCallerId: Boolean, onBack: () -> Unit,
) {
    val history = controller.history
    var explicitKeypad by remember(controller) { mutableStateOf<Boolean?>(when {
        initiallyKeypad -> true
        history.hasActivity() -> false
        history.confirmedEmpty() -> true
        else -> null
    }) }
    var filter by remember(controller) { mutableStateOf(PhoneHistoryFilter.Recents) }
    var filterMenu by remember(controller) { mutableStateOf(false) }
    var selectedCall by remember(controller) { mutableStateOf<RecentCommunicationCall?>(null) }
    var selectedService by remember(controller) { mutableStateOf<PrivatePhoneReceipt?>(null) }
    var composer by remember(controller) { mutableStateOf<PrivatePhoneDraft?>(null) }
    val searchField = remember(controller) { TextFieldState() }
    val query by remember(searchField) { derivedStateOf { searchField.text.toString() } }
    var refresh by remember(controller) { mutableIntStateOf(0) }
    var callerRefresh by remember(controller) { mutableIntStateOf(0) }
    var foregroundRefresh by remember(controller) { mutableIntStateOf(0) }
    var callerIdLoading by remember(controller) { mutableStateOf(managedCalling && controller.callerId == null) }
    val historyRevision by model.phoneHistoryRevision.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val fence = model.presentationAuthorityFence()
    val keypad = explicitKeypad == true
    fun back() {
        when {
            composer != null -> composer = null
            selectedService != null -> selectedService = null
            selectedCall != null -> selectedCall = null
            keypad -> explicitKeypad = false
            else -> onBack()
        }
    }
    suspend fun load(source: PhoneHistorySource, append: Boolean, quiet: Boolean) {
        val cursor = if (append && source == PhoneHistorySource.Calls) history.calls?.cursor else null
        val before = if (append) source.service?.let { history.service(it)?.before } else null
        if (append && cursor == null && before == null) return
        val epoch = history.begin(source)
        try {
            if (source == PhoneHistorySource.Calls) {
                val page = model.communication(owner) { recentCommunicationCalls(owner, cursor) }
                history.acceptCalls(epoch, page, append)
            } else {
                val kind = requireNotNull(source.service)
                val page = model.communication(owner) { privatePhoneHistory(owner, kind, before) }
                history.acceptService(kind, epoch, page, append)
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) {
            val closed = error is ApiFailure && (error.status == 401 || error.isDefinitivePresentationClosure)
            if (history.accepts(source, epoch)) {
                if (error is ApiFailure && error.status == 401) {
                    PhoneHistorySource.entries.forEach(history::invalidate)
                    controller.contacts.clear()
                    selectedCall = null; selectedService = null; composer = null
                } else {
                    val transient = error is java.io.IOException || error is ApiFailure && error.retryable
                    // The call-history cursor can be explicitly rejected after
                    // a history change. Only that invalid cursor must restart;
                    // a temporary failure retries the exact earlier page.
                    val rejectedCursor = append && error is ApiFailure && !error.retryable && error.status in setOf(400, 409)
                    history.fail(source, epoch, closed, append && !rejectedCursor, quiet && transient)
                    if (closed && source == PhoneHistorySource.Calls) selectedCall = null
                    if (closed && source.service == selectedService?.kind) selectedService = null
                }
            }
        } finally { history.finish(source, epoch) }
    }
    suspend fun loadSources(sources: List<PhoneHistorySource>, read: HistoryRead) {
        // The explicit buttons are disabled during a read; ignore a second
        // tap arriving before recomposition instead of queuing extra pages.
        if (read != HistoryRead.Refresh && history.reading) return
        history.withReadLease {
            for (source in sources) {
                currentCoroutineContext().ensureActive()
                if (model.communicationOwner() != owner || model.presentationAuthorityFence() != fence)
                    return@withReadLease
                val append = when (read) {
                    HistoryRead.Refresh -> false
                    HistoryRead.Retry -> history.retryAppend(source) ?: continue
                    HistoryRead.More -> if (source !in history.failed && history.more(source)) true else continue
                }
                load(source, append, quiet = read == HistoryRead.Refresh)
            }
        }
    }
    LaunchedEffect(controller, owner, refresh, foregroundRefresh, historyRevision) {
        loadSources(PhoneHistorySource.entries, HistoryRead.Refresh)
    }
    val hasActivity = history.hasActivity()
    val confirmedEmpty = history.confirmedEmpty()
    LaunchedEffect(controller, hasActivity, confirmedEmpty) {
        if (explicitKeypad == null) {
            if (hasActivity) explicitKeypad = false
            else if (confirmedEmpty) explicitKeypad = true
        }
    }
    var lineRefresh by remember(controller) { mutableIntStateOf(0) }
    var lineRead by remember(controller, refresh, owner, foregroundRefresh, fence, lineRefresh) { mutableStateOf(LineRead.Loading) }
    LaunchedEffect(controller, refresh, owner, foregroundRefresh, fence, lineRefresh) {
        try {
            controller.lines = controller.readMember(model, owner, fence) { model.communication(owner) { callingLines(owner) } }
            lineRead = LineRead.Ready
        }
        catch (error: Exception) {
            if (error is CancellationException) throw error
            if (error is ApiFailure && error.isDefinitivePresentationClosure) controller.lines = null
            lineRead = LineRead.Failed
        }
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var foreground by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) }
    DisposableEffect(lifecycle, owner) {
        var stopped = false
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) { stopped = true; foreground = false }
            if (event == Lifecycle.Event.ON_START) foreground = true
            if (stopped && event == Lifecycle.Event.ON_START) {
                stopped = false; callerRefresh++; foregroundRefresh++
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    LaunchedEffect(controller, refresh, callerRefresh, owner, managedCalling, advertisedCallerId) {
        if (!managedCalling) {
            controller.callerId = null
            callerIdLoading = false
            return@LaunchedEffect
        }
        callerIdLoading = true
        try { controller.callerId = controller.readMember(model, owner, fence) { model.communication(owner) { sponsoredCallerId() } } }
        catch (error: Exception) {
            if (error is CancellationException) throw error
            controller.callerId = null // Retained choice is not current caller-ID proof.
        } finally { callerIdLoading = false }
    }
    fun contactFor(number: String?): PhoneContactDisplay? =
        if (model.communicationOwner() == owner && model.presentationAuthorityFence() == fence)
            controller.contacts.display(number) else null
    val rows = history.rows(filter, query) { contactFor(it)?.label?.name }
    // Deliberate filter changes have their own list state; initial independent
    // source arrival keeps the top only until the user scrolls or all settle.
    // Later same-filter refreshes retain the existing anchor.
    val listState = key(filter) { rememberLazyListState() }
    var initialTop by remember(listState) {
        mutableStateOf(!filter.sources.all { history.known(it) || it in history.failed })
    }
    LaunchedEffect(query) {
        if (query.isNotEmpty()) { initialTop = false; explicitKeypad = false }
    }
    val settled = filter.sources.all { history.known(it) || it in history.failed } &&
        filter.sources.none { it in history.loading }
    val showingList = composer == null && selectedCall == null && selectedService == null && !keypad
    LaunchedEffect(listState, listState.isScrollInProgress) {
        if (listState.isScrollInProgress) initialTop = false
    }
    LaunchedEffect(listState, rows.firstOrNull()?.key, settled, showingList) {
        if (showingList && initialTop) {
            if (rows.isNotEmpty()) listState.requestScrollToItem(0)
            if (settled) initialTop = false
        }
    }
    val byKey = remember(rows) { rows.associateBy(PhoneActivityRow::key) }
    val visibleNumbers by remember(listState, byKey, selectedCall, selectedService, showingList, foreground) {
        derivedStateOf {
            if (!foreground) emptyList()
            else if (showingList) listState.layoutInfo.visibleItemsInfo.mapNotNull { item ->
                (item.key as? String)?.let { byKey[it]?.peerNumber }
            }.distinct().take(24)
            else listOfNotNull((selectedCall as? RecentCommunicationCall.Telephone)?.phoneNumber, selectedService?.identity)
        }
    }
    val contactStamp = remember(controller, refresh, foregroundRefresh, historyRevision) { Any() }
    LaunchedEffect(controller, contactStamp, visibleNumbers, foreground) {
        if (foreground && visibleNumbers.isNotEmpty()) controller.contacts.resolve(model, owner, visibleNumbers, contactStamp)
    }
    fun composeService(kind: PrivatePhoneHistory) { composer = controller.draft(kind) }
    BackHandler { back() }
    composer?.let { draft ->
        PrivatePhoneComposer(model, owner, draft, completed = { receipt ->
            controller.complete(draft)
            composer = null
            selectedService = receipt
            refresh++
        }, close = { composer = null })
        return
    }
    selectedService?.let { receipt ->
        PrivatePhoneReceiptDetail(model, owner, receipt, historyRevision,
            contact = contactFor(receipt.identity),
            invalidated = { history.invalidate(receipt.kind.source()) }, close = { selectedService = null })
        return
    }
    val selected = selectedCall
    if (selected != null) {
        val telephone = selected as? RecentCommunicationCall.Telephone
        val callbackNumber = telephone?.callbackNumber
        Column(Modifier.fillMaxSize().padding(bottom = 16.dp)) {
            CommunicationTitle(R.string.comm_call_details, ::back)
            Column(Modifier.verticalScroll(rememberScrollState())) {
                CallHistoryRow(selected, contact = contactFor(telephone?.phoneNumber), onClick = null)
                if (foreground && telephone != null && callbackNumber != null) {
                    key(selected, fence, foregroundRefresh) {
                        PhoneCallbackPreview(model, owner, controller, lineRead, { lineRefresh++ }, telephone, callbackNumber,
                            managedCalling, advertisedCallerId, callerIdLoading, refreshCallerId = { callerRefresh++ })
                    }
                }
            }
        }
        return
    }
    if (keypad) {
        PhoneKeypad(model, owner, number, changeNumber, controller.lines.orEmpty(), managedCalling,
            advertisedCallerId, controller.callerId, callerIdLoading,
            { controller.callerId = it }, { callerRefresh++ }, ::composeService, ::back)
        return
    }
    val failedSources = filter.sources.filter { it in history.failed }
    val moreSources = filter.sources.filter { history.more(it) && it !in history.failed }
    val emptyMessage = if (rows.isEmpty() && settled && failedSources.isEmpty()) {
        when {
            query.isNotBlank() -> "No matches in loaded activity"
            history.exhausted(filter) -> filter.emptyMessage
            else -> null
        }
    } else null
    val scroll = key(filter) { TopAppBarDefaults.exitUntilCollapsedScrollBehavior() }
    Column(Modifier.fillMaxSize().nestedScroll(scroll.nestedScrollConnection)) {
        CommunicationTitle(localized(filter.title), scrollBehavior = scroll) {
            IconButton(onClick = { explicitKeypad = true },
                modifier = Modifier.testTag("phone-open-keypad")) {
                Icon(painterResource(R.drawable.ms_dialpad), stringResource(R.string.comm_open_keypad))
            }
            Box {
                IconButton(onClick = { explicitKeypad = false; filterMenu = true }, modifier = Modifier.testTag("phone-filter-menu")) {
                    Icon(painterResource(R.drawable.ms_filter_list), localized("Filter"))
                }
                DropdownMenu(expanded = filterMenu, onDismissRequest = { filterMenu = false }) {
                    PhoneHistoryFilter.entries.forEach { choice ->
                        DropdownMenuItem(text = { Text(localized(choice.title)) }, onClick = {
                            filterMenu = false; filter = choice; explicitKeypad = false
                            searchField.edit { replace(0, length, "") }
                        }, leadingIcon = if (choice == filter) {{ Icon(painterResource(R.drawable.ms_check), null) }} else null,
                            modifier = Modifier.testTag("phone-filter-${choice.name.lowercase()}"))
                    }
                }
            }
            PhoneComposeMenu(::composeService)
        }
        key(filter) {
            NativeSearch(searchField, "communication-search") { dismissSearch ->
                if (failedSources.isNotEmpty()) Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(localized("Couldn’t load activity"), Modifier.weight(1f), color = MaterialTheme.colorScheme.error)
                    TextButton(onClick = { scope.launch { loadSources(failedSources, HistoryRead.Retry) } },
                        enabled = !history.reading) { Text(stringResource(R.string.comm_retry)) }
                }
                if (rows.isEmpty() && filter.sources.any { it in history.loading || !history.known(it) && it !in history.failed })
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                LazyColumn(Modifier.testTag("phone-activity-list"), state = listState) {
                    if (emptyMessage != null) item {
                        Text(localized(emptyMessage), Modifier.padding(16.dp))
                    }
                    itemsIndexed(rows, key = { _, row -> row.key }) { index, row ->
                        when (row) {
                            is PhoneActivityRow.Call -> CallHistoryRow(row.value, contactFor(row.peerNumber)) { dismissSearch(); selectedCall = row.value }
                            is PhoneActivityRow.Service -> PhoneServiceRow(row.value, contactFor(row.peerNumber)) { dismissSearch(); selectedService = row.value }
                        }
                        if (index < rows.lastIndex) HorizontalDivider(Modifier.padding(start = 72.dp, end = 16.dp))
                    }
                    if (moreSources.isNotEmpty()) item {
                        Text(localized("More activity may be available."), Modifier.padding(horizontal = 16.dp), style = MaterialTheme.typography.bodySmall)
                        TextButton(enabled = !history.reading, onClick = {
                            scope.launch { loadSources(moreSources, HistoryRead.More) }
                        }) { Text(stringResource(R.string.comm_more)) }
                    }
                }
            }
        }
    }
}

@Composable
private fun PhoneComposeMenu(choose: (PrivatePhoneHistory) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        FilledIconButton(onClick = { open = true }, shapes = IconButtonDefaults.shapes(),
            modifier = Modifier.testTag("phone-compose")) {
            Icon(painterResource(R.drawable.ms_edit), localized("New message"))
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            DropdownMenuItem(text = { Text(stringResource(R.string.comm_new_text)) },
                leadingIcon = { Icon(painterResource(R.drawable.ms_sms), null) },
                modifier = Modifier.testTag("phone-compose-texts"), onClick = { open = false; choose(PrivatePhoneHistory.Texts) })
            DropdownMenuItem(text = { Text(stringResource(R.string.comm_send_fax)) },
                leadingIcon = { Icon(painterResource(R.drawable.ms_print), null) },
                modifier = Modifier.testTag("phone-compose-faxes"), onClick = { open = false; choose(PrivatePhoneHistory.Faxes) })
        }
    }
}

@Composable
private fun CallHistoryRow(row: RecentCommunicationCall, contact: PhoneContactDisplay? = null, onClick: (() -> Unit)?) {
    val exactNumber = (row as? RecentCommunicationCall.Telephone)?.phoneNumber
    val known = contact?.takeIf { it.label.number == exactNumber }
    val title = when (row) {
        is RecentCommunicationCall.Telephone -> known?.label?.name ?: exactNumber ?: row.number
        is RecentCommunicationCall.Basstok -> row.connectedPeople.joinToString(", ")
    }
    val description = when (row) {
        is RecentCommunicationCall.Telephone -> if (row.isMissed) localized("Missed call")
            else stringResource(if (row.direction == PhoneCallDirection.incoming) R.string.comm_incoming else R.string.comm_outgoing)
        is RecentCommunicationCall.Basstok -> stringResource(if (row.status == "interrupted") R.string.comm_interrupted
            else if (row.media == CallMedia.Video) R.string.comm_video_call else R.string.comm_basstok_audio) + " · " +
            localized(if (row.direction == PhoneCallDirection.incoming) "Incoming" else "Outgoing")
    }
    val scheme = MaterialTheme.colorScheme
    val missed = row is RecentCommunicationCall.Telephone && row.isMissed
    val incoming = when (row) {
        is RecentCommunicationCall.Telephone -> row.direction == PhoneCallDirection.incoming
        is RecentCommunicationCall.Basstok -> row.direction == PhoneCallDirection.incoming
    }
    val video = row is RecentCommunicationCall.Basstok && row.media == CallMedia.Video
    val (container, foreground) = when {
        missed -> scheme.errorContainer to scheme.onErrorContainer
        video -> scheme.tertiaryContainer to scheme.onTertiaryContainer
        incoming -> scheme.secondaryContainer to scheme.onSecondaryContainer
        else -> scheme.primaryContainer to scheme.onPrimaryContainer
    }
    val headline: @Composable () -> Unit = { Text(title.ifBlank { stringResource(R.string.comm_unknown_caller) },
        maxLines = if (onClick == null) 3 else 1, overflow = TextOverflow.Ellipsis) }
    val support: @Composable () -> Unit = {
        Column {
            if (onClick == null && known != null && exactNumber != null) Text(exactNumber)
            Text(description, color = if (missed) scheme.error else scheme.onSurfaceVariant,
                maxLines = if (onClick == null) 3 else 1, overflow = TextOverflow.Ellipsis)
        }
    }
    val leading: @Composable () -> Unit = {
        val icon = when (row) {
                is RecentCommunicationCall.Telephone -> when {
                    row.isMissed -> painterResource(R.drawable.ms_call_missed)
                    row.direction == PhoneCallDirection.incoming -> painterResource(R.drawable.ms_call_received)
                    else -> painterResource(R.drawable.ms_call_made)
                }
                is RecentCommunicationCall.Basstok -> if (row.media == CallMedia.Video) painterResource(R.drawable.ms_videocam) else painterResource(R.drawable.ms_call)
            }
        PhoneActivityIdentity(icon, known, PhoneActivityRow.Call(row).key, container, foreground)
    }
    val trailing: @Composable () -> Unit = { Text(relative(row.createdAt.toString()), style = MaterialTheme.typography.labelSmall) }
    if (onClick == null) ListItem(content = headline, supportingContent = support, leadingContent = leading, trailingContent = trailing)
    else ListItem(onClick = onClick,
        modifier = Modifier.fillMaxWidth().testTag(PhoneActivityRow.Call(row).key),
        leadingContent = leading, supportingContent = support, trailingContent = trailing, content = headline)
}

@Composable
private fun PhoneCallbackPreview(
    model: BasstokViewModel, owner: MemberIdentity, controller: PhoneJourneyController, lineRead: LineRead, retryLines: () -> Unit,
    call: RecentCommunicationCall.Telephone, number: String, managedCalling: Boolean,
    advertisedCallerId: Boolean, callerIdLoading: Boolean, refreshCallerId: () -> Unit,
) {
    val managed = call.usesManagedLine(owner)
    val line = controller.lines?.let { call.callbackLine(owner, it) }
    val selection = if (managed && managedCalling) PhoneSelection.Managed else line?.selection
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        when {
            !managed && lineRead == LineRead.Failed -> CommunicationRetry(retryLines)
            !managed && lineRead == LineRead.Loading -> LinearProgressIndicator(Modifier.fillMaxWidth())
            selection == null -> Text(stringResource(R.string.comm_callback_line_unavailable),
                color = MaterialTheme.colorScheme.error)
            else -> {
                Text(line?.label ?: stringResource(R.string.comm_basstok_line))
                PhoneCallPreviewControls(model, owner, number, selection, controller.callerId,
                    advertisedCallerId, callerIdLoading, { controller.callerId = it }, refreshCallerId,
                    retryRoute = if (managed) null else retryLines,
                    callLabel = if (call.direction == PhoneCallDirection.incoming) R.string.comm_call_back else R.string.comm_call_again)
            }
        }
    }
}

private enum class PhonePreviewFailure { Retry, CallerIdUnavailable }

@Composable
private fun PhoneKeypad(
    model: BasstokViewModel, owner: MemberIdentity, number: String, change: (String) -> Unit,
    lines: List<CallingLine>, managedCalling: Boolean, advertisedCallerId: Boolean,
    callerId: SponsoredCallerId?, callerIdLoading: Boolean,
    updateCallerId: (SponsoredCallerId?) -> Unit, refreshCallerId: () -> Unit,
    composeService: (PrivatePhoneHistory) -> Unit, back: () -> Unit,
) {
    var selected by remember(managedCalling) {
        mutableStateOf<PhoneSelection?>(if (managedCalling) PhoneSelection.Managed else lines.firstOrNull()?.selection)
    }
    var selecting by remember { mutableStateOf(false) }
    val normalized = pickedPhoneNumber(number)?.takeIf(::validPhoneNumber)
    val selectedLine = lines.singleOrNull { it.selection == selected }
    val availableSelection = selected.takeIf { it == PhoneSelection.Managed && managedCalling || selectedLine != null }

    Column(Modifier.fillMaxSize()) {
        CommunicationTitle(R.string.comm_keypad, back) {
            PhoneComposeMenu(composeService)
        }
        Column(Modifier.fillMaxWidth().weight(1f).verticalScroll(rememberScrollState()).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            OutlinedTextField(number, { change(it.take(32)) }, label = { Text(stringResource(R.string.comm_phone_number)) },
                singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone),
                modifier = Modifier.widthIn(max = 380.dp).fillMaxWidth().testTag("calls-number"))
            if (lines.isNotEmpty() || selected != PhoneSelection.Managed) Box {
                OutlinedButton(onClick = { selecting = true }) {
                    Text(selectedLine?.label ?: stringResource(if (selected == PhoneSelection.Managed) R.string.comm_basstok_line else R.string.comm_unavailable))
                }
                DropdownMenu(expanded = selecting, onDismissRequest = { selecting = false }) {
                    if (managedCalling) DropdownMenuItem(text = { Text(stringResource(R.string.comm_basstok_line)) },
                        onClick = { selected = PhoneSelection.Managed; selecting = false })
                    lines.forEach { line ->
                        DropdownMenuItem(text = { Text(line.label) }, onClick = { selected = line.selection; selecting = false })
                    }
                }
            }
            PhoneCallPreviewControls(model, owner, normalized, availableSelection, callerId,
                advertisedCallerId, callerIdLoading, updateCallerId, refreshCallerId) { answering ->
                PhoneContactButton(model.sessionEpoch, enabled = !answering) { change(it) }
                Column(Modifier.widthIn(max = 360.dp).fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    listOf("123", "456", "789", "+0⌫").forEach { row ->
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            row.forEach { digit ->
                                FilledTonalButton(onClick = {
                                    change(if (digit == '⌫') number.dropLast(1) else (number + digit).take(32))
                                }, shapes = ButtonDefaults.shapesFor(ButtonDefaults.MediumContainerHeight),
                                    modifier = Modifier.weight(1f).heightIn(min = ButtonDefaults.MediumContainerHeight).testTag("keypad-$digit")) {
                                    if (digit == '⌫') Icon(painterResource(R.drawable.ms_backspace), localized("Delete"))
                                    else Text(digit.toString(), style = MaterialTheme.typography.headlineLargeEmphasized)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PhoneCallPreviewControls(
    model: BasstokViewModel, owner: MemberIdentity, normalized: String?, selected: PhoneSelection?,
    callerId: SponsoredCallerId?, advertisedCallerId: Boolean, callerIdLoading: Boolean,
    updateCallerId: (SponsoredCallerId?) -> Unit, refreshCallerId: () -> Unit,
    retryRoute: (() -> Unit)? = null, callLabel: Int = R.string.comm_call,
    dialPad: @Composable (answering: Boolean) -> Unit = {},
) {
    var preview by remember { mutableStateOf<PhonePreview?>(null) }
    var failure by remember { mutableStateOf<PhonePreviewFailure?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    var callerChoice by remember(owner) { mutableStateOf(model.callerIdChoice(owner)) }
    var choosingCallerId by remember { mutableStateOf(false) }
    val callerIntent = callerChoice.takeIf { selected == PhoneSelection.Managed &&
        (advertisedCallerId || callerId != null || it == CallerIdChoice.VerifiedPersonal) }
    val callerReady = when (callerIntent) {
        null -> true
        CallerIdChoice.Basstok -> callerId != null
        CallerIdChoice.VerifiedPersonal -> callerId?.personalStatus == PersonalCallerIdStatus.Available
    }
    val expectedCallerNumber = when (callerIntent) {
        CallerIdChoice.Basstok -> callerId?.basstokNumber
        CallerIdChoice.VerifiedPersonal -> callerId?.personalNumber
        null -> null
    }
    val exact = preview?.takeIf { it.number == normalized && it.selection == selected &&
        it.callerId == callerIntent && callerReady &&
        (callerIntent == null || expectedCallerNumber != null &&
            (it.identity as? OutgoingPhoneIdentity.Number)?.value == expectedCallerNumber) }
    val calling by model.foregroundPhoneCalls.state.collectAsStateWithLifecycle()
    val cleanup by model.foregroundPhoneCalls.cleanup.state.collectAsStateWithLifecycle()

    fun choose(value: CallerIdChoice) {
        model.chooseCallerId(owner, value)
        callerChoice = value
        choosingCallerId = false
        preview = null
        failure = null
        reload++
    }

    LaunchedEffect(callerId == null) { if (callerId == null) choosingCallerId = false }
    LaunchedEffect(normalized, selected, callerIntent, callerId, reload) {
        preview = null
        failure = null
        val target = normalized ?: return@LaunchedEffect
        val route = selected ?: return@LaunchedEffect
        if (!callerReady) return@LaunchedEffect
        delay(250)
        try {
            val result = model.communication(owner) { phonePreview(target, route, callerIntent) }
            if (callerIntent != null) {
                require((result.identity as? OutgoingPhoneIdentity.Number)?.value == expectedCallerNumber &&
                    expectedCallerNumber != null)
            }
            preview = result
        }
        catch (error: Exception) {
            if (error is CancellationException) throw error
            failure = if (callerIntent != null && error.callerIdUnavailable()) PhonePreviewFailure.CallerIdUnavailable
                else PhonePreviewFailure.Retry
        }
    }

    if (selected == PhoneSelection.Managed && callerId != null) {
        TextButton(onClick = { choosingCallerId = true },
            enabled = !calling.answering && calling.call == null && calling.outgoingNumber == null,
            modifier = Modifier.testTag("phone-caller-id")) {
            val label = when (callerChoice) {
                CallerIdChoice.Basstok -> callerId.basstokNumber
                CallerIdChoice.VerifiedPersonal -> callerId.personalNumber
            }
            Text(localized("Calling from") + " · " + label)
        }
    }
    if (selected == PhoneSelection.Managed && !callerReady) {
        if (callerIdLoading && callerId == null) Text(localized("Loading…"), style = MaterialTheme.typography.bodySmall)
        else {
            Text(localized("Not available"), color = MaterialTheme.colorScheme.error,
                style = MaterialTheme.typography.bodySmall)
            // No choices are presented from a stale capability. Retiring a
            // saved personal intent still requires an explicit Basstok tap.
            if (callerId == null) TextButton(onClick = refreshCallerId) { Text(localized("Refresh status")) }
            if (callerChoice == CallerIdChoice.VerifiedPersonal &&
                (callerId == null || callerId.personalStatus == PersonalCallerIdStatus.Unavailable))
                TextButton(onClick = { runCatching { choose(CallerIdChoice.Basstok) }.onFailure { failure = PhonePreviewFailure.Retry } },
                    modifier = Modifier.testTag("phone-use-basstok-caller-id")) { Text(localized("Use Basstok number")) }
        }
    }
    dialPad(calling.answering)
    when (failure) {
        PhonePreviewFailure.Retry -> CommunicationRetry { retryRoute?.invoke() ?: run { reload++ } }
        PhonePreviewFailure.CallerIdUnavailable -> {
            Text(localized("The selected caller ID is unavailable for this destination."),
                color = MaterialTheme.colorScheme.error, modifier = Modifier.testTag("phone-caller-id-unavailable"))
            if (callerIntent == CallerIdChoice.VerifiedPersonal && callerReady) {
                TextButton(onClick = { runCatching { choose(CallerIdChoice.Basstok) }.onFailure { failure = PhonePreviewFailure.Retry } },
                    modifier = Modifier.testTag("phone-use-basstok-caller-id")) { Text(localized("Use Basstok number")) }
            } else TextButton(onClick = { reload++ }) { Text(localized("Retry")) }
        }
        null -> Unit
    }
    if (exact != null) {
        val identity = exact.identity
        if (identity is OutgoingPhoneIdentity.Number) Text(stringResource(R.string.comm_caller_id, identity.value))
        Text(stringResource(when {
            !exact.available -> R.string.comm_paid_call_unavailable
            selected == PhoneSelection.Managed -> R.string.comm_paid_call_available
            else -> R.string.comm_provider_call
        }), style = MaterialTheme.typography.bodySmall)
    }
    val ready = if (exact?.available == true) PhoneReadiness(model.phoneRuntime, denied = {}) else false
    Button(onClick = {
        if (exact != null && model.communicationOwner() == owner) {
            if (!model.phoneRuntime.start(exact)) failure = PhonePreviewFailure.Retry
            preview = null
            reload++
        }
    }, shapes = ButtonDefaults.shapesFor(ButtonDefaults.MediumContainerHeight), enabled = ready && exact?.available == true && calling.call == null && !calling.answering &&
        calling.outgoingNumber == null && cleanup == PhoneCleanupState.Idle,
        modifier = Modifier.widthIn(max = 360.dp).fillMaxWidth().heightIn(min = ButtonDefaults.MediumContainerHeight).testTag("calls-continue")) {
        Icon(painterResource(R.drawable.ms_call_filled), null)
        Spacer(Modifier.width(8.dp))
        Text(stringResource(callLabel))
    }
    if (choosingCallerId && callerId != null) key(owner, callerId.personalNumber) {
        SponsoredCallerIdSettings(model, owner, callerId, callerChoice,
            updateCallerId, choose = ::choose, close = { choosingCallerId = false })
    }
}

@Composable
internal fun SponsoredCallerIdSettings(
    model: BasstokViewModel, owner: MemberIdentity, identity: SponsoredCallerId, choice: CallerIdChoice,
    update: (SponsoredCallerId?) -> Unit, choose: (CallerIdChoice) -> Unit, close: () -> Unit,
) {
    var pending by remember(owner, identity.personalNumber) { mutableStateOf<PendingPhone?>(null) }
    var code by remember(owner, identity.personalNumber) { mutableStateOf("") }
    var busy by remember(owner, identity.personalNumber) { mutableStateOf(false) }
    var error by remember(owner, identity.personalNumber) { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    val choiceError = stringResource(R.string.comm_action_failed)
    fun select(value: CallerIdChoice) {
        try { choose(value) } catch (_: Exception) { error = choiceError }
    }
    fun sendCode() {
        if (busy || identity.personalStatus != PersonalCallerIdStatus.VerificationRequired) return
        busy = true; error = null
        scope.launch {
            try {
                pending = model.requestSponsoredCallerIdCode(owner, identity.personalNumber)
                code = ""
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) { error = (failure as? ApiFailure)?.message
                ?: localized("Phone verification is temporarily unavailable.") }
            finally { busy = false }
        }
    }
    AlertDialog(
        onDismissRequest = { if (!busy) close() },
        title = { Text(localized("Calling from")) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                ListItem(
                    headlineContent = { Text("Basstok") },
                    supportingContent = { Text(identity.basstokNumber) },
                    leadingContent = { RadioButton(selected = choice == CallerIdChoice.Basstok, onClick = null) },
                    modifier = Modifier.clickable(enabled = !busy) { select(CallerIdChoice.Basstok) },
                )
                Text(localized("Caller ID depends on the destination and phone service. Your verified number is used only when allowed. Check the outgoing number in Phone before calling."),
                    style = MaterialTheme.typography.bodySmall)
                identity.let { current ->
                    val available = current.personalStatus == PersonalCallerIdStatus.Available
                    ListItem(
                        headlineContent = { Text(localized("Your verified number")) },
                        supportingContent = { Text(current.personalNumber) },
                        leadingContent = { RadioButton(selected = choice == CallerIdChoice.VerifiedPersonal, onClick = null,
                            enabled = available && !busy) },
                        modifier = Modifier.clickable(enabled = available && !busy) { select(CallerIdChoice.VerifiedPersonal) },
                    )
                    if (current.personalStatus == PersonalCallerIdStatus.VerificationRequired) {
                        Text(localized("Verifying also allows Basstok to show this number on voice calls where supported."),
                            style = MaterialTheme.typography.bodySmall)
                        val verification = pending
                        if (verification == null) {
                            Button(enabled = !busy, onClick = ::sendCode) { Text(localized("Text me a code")) }
                        } else {
                            Text(verification.phoneNumber, style = MaterialTheme.typography.bodySmall)
                            OutlinedTextField(code, { code = it.filter { digit -> digit in '0'..'9' }.take(6) }, enabled = !busy,
                                label = { Text(localized("Verification code")) }, singleLine = true,
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                                modifier = Modifier.semantics { contentType = ContentType.SmsOtpCode })
                            Button(enabled = !busy && validSponsoredCallerIdCode(code), onClick = {
                                busy = true; error = null
                                scope.launch {
                                    try {
                                        val fresh = model.completeSponsoredCallerIdCode(owner, verification, code)
                                        update(fresh); pending = null; code = ""
                                    } catch (cancelled: CancellationException) { throw cancelled }
                                    catch (failure: Exception) { error = (failure as? ApiFailure)?.message
                                        ?: localized("Phone verification is temporarily unavailable.") }
                                    finally { busy = false }
                                }
                            }) { Text(localized("Verify")) }
                            TextButton(onClick = ::sendCode, enabled = !busy) { Text(localized("Send a new code")) }
                        }
                    } else if (!available) {
                        Text(localized("Not available"), style = MaterialTheme.typography.bodySmall)
                    }
                }
                if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = { TextButton(onClick = close, enabled = !busy) { Text(localized("Done")) } },
    )
}
