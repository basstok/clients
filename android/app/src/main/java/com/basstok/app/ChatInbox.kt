package com.basstok.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.basstok.app.api.*
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private val ChatFolder.label: Int get() = when (this) {
    ChatFolder.Inbox -> R.string.comm_inbox
    ChatFolder.Archive -> R.string.comm_archive
    ChatFolder.Trash -> R.string.comm_deleted
}

internal class ChatInboxController {
    var inbox by mutableStateOf<FiledChats?>(null)
}

@Composable
internal fun ChatInbox(
    model: BasstokViewModel, owner: MemberIdentity, controller: ChatInboxController,
    openChat: (FiledChat) -> Unit, compose: () -> Unit,
    selectedChat: ChatLocator?, onActivity: () -> Unit,
    folderState: MutableState<ChatFolder?>, searchField: TextFieldState,
    search: SearchBarState, searchScope: CoroutineScope,
    pageSelection: Pair<ChatFolder?, String>,
    pageState: MutableState<FiledChats?>,
) {
    var folder by folderState
    val query by remember(searchField) { derivedStateOf { searchField.text.toString().trim() } }
    var page by pageState
    var failure by remember(controller) { mutableStateOf(false) }
    var loading by remember(controller) { mutableStateOf(false) }
    var menu by remember(controller) { mutableStateOf<String?>(null) }
    var mutating by remember(controller) { mutableStateOf(false) }
    var refresh by remember(controller) { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    val listState = key(controller) { rememberLazyListState() }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var foreground by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ -> foreground = lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val previews = remember(controller, foreground, folder) { ChatPreviewWindow() }
    // The pane and its route can recompose separately. Never present a result
    // whose exact folder/normalized query belongs to the retired selection.
    val shownPage = page.takeIf { pageSelection == (folder to query) }
    val rows = shownPage?.items.orEmpty()
    val byKey = remember(rows) { rows.associateBy { "${it.accountId}/${it.chat.id}" } }
    val visiblePreviews by remember(listState, byKey, owner, foreground) {
        derivedStateOf {
            if (!foreground) emptyList() else listState.layoutInfo.visibleItemsInfo.mapNotNull { info ->
                (info.key as? String)?.let { byKey[it]?.previewReference(owner) }
            }.distinct()
        }
    }
    LaunchedEffect(previews, visiblePreviews) {
        if (foreground && model.communicationOwner() == owner)
            previews.resolve(visiblePreviews) { id -> model.communication(owner) { asset(id) } }
    }

    fun select(next: ChatFolder?) {
        folder = next
        searchField.edit { replace(0, length, "") }
        menu = null
        failure = false
    }
    suspend fun load(cursor: String? = null) {
        val target = folder ?: return
        val term = query
        if (pageSelection != (target to term)) return
        val fresh = model.communication(owner) { filedChats(owner, target, term, cursor) }
        if (target == folder && term == query && pageSelection == (target to term)) {
            val previous = if (cursor == null) emptyList() else page?.items.orEmpty()
            val current = fresh.copy(items = (previous + fresh.items).distinctBy { it.accountId to it.chat.id })
            page = current
            if (target == ChatFolder.Inbox && term.isEmpty()) controller.inbox = current
            failure = false
        }
    }
    fun fail(error: Exception) {
        if (error is CancellationException) throw error
        if (error is ApiFailure && error.isDefinitivePresentationClosure) {
            page = null
            controller.inbox = null
        }
        failure = true
    }
    LaunchedEffect(controller, folder, query, pageState, refresh) {
        if (folder == null || pageSelection != (folder to query)) return@LaunchedEffect
        if (query.isNotBlank()) delay(300)
        loading = true
        try { load() }
        catch (error: Exception) {
            if (page == null || error !is java.io.IOException) fail(error)
        } finally { loading = false }
    }
    BackHandler(enabled = folder != null && selectedChat == null) { select(null) }

    val scroll = key(folder) { TopAppBarDefaults.exitUntilCollapsedScrollBehavior() }
    Column(Modifier.fillMaxSize().nestedScroll(scroll.nestedScrollConnection)) {
        CommunicationTitle(folder?.label ?: R.string.comm_folders, if (folder == null) null else { { select(null) } }, scroll) {
            IconButton(onClick = onActivity, modifier = Modifier.testTag("open-activity")) {
                Icon(painterResource(R.drawable.ms_notifications), stringResource(R.string.comm_activity))
            }
            FilledIconButton(onClick = compose, shapes = IconButtonDefaults.shapes(), modifier = Modifier.testTag("messages-compose")) {
                Icon(painterResource(R.drawable.ms_edit), stringResource(R.string.comm_new_message))
            }
        }
        if (folder == null) {
            Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
                ChatFolder.entries.forEachIndexed { index, target ->
                    ListItem(onClick = { select(target) },
                        leadingContent = { Icon(painterResource(when (target) {
                            ChatFolder.Inbox -> R.drawable.ms_inbox
                            ChatFolder.Archive -> R.drawable.ms_archive
                            ChatFolder.Trash -> R.drawable.ms_delete
                        }), null) },
                        trailingContent = { Icon(painterResource(R.drawable.ms_chevron_right), null) }) {
                        Text(stringResource(target.label))
                    }
                    if (index < ChatFolder.entries.lastIndex) HorizontalDivider(Modifier.padding(start = 56.dp, end = 16.dp))
                }
            }
            return@Column
        }
        key(folder) {
            NativeSearch(searchField, "communication-search", search = search, scope = searchScope) { dismissSearch ->
                if (failure) CommunicationRetry { failure = false; refresh++ }
                if (loading && shownPage == null) LinearProgressIndicator(Modifier.fillMaxWidth())
                LazyColumn(state = listState) {
                    if (shownPage?.items?.isEmpty() == true && shownPage?.cursor == null) item {
                        Column(Modifier.padding(16.dp)) {
                            Text(stringResource(R.string.comm_no_messages))
                            Button(onClick = compose, modifier = Modifier.testTag("empty-new-message")) {
                                Text(stringResource(R.string.comm_new_message))
                            }
                        }
                    }
                    itemsIndexed(rows, key = { _, it -> "${it.accountId}/${it.chat.id}" }) { index, entry ->
                        val chat = entry.chat
                        val title = chat.displayTitleFor(owner)
                        val peer = chat.participants.singleOrNull { it.identity != owner && it.accountId == owner.accountId }
                        ListItem(selected = selectedChat == chat.locator(entry.accountId), onClick = { dismissSearch(); openChat(entry) },
                            supportingContent = {
                                val kind = if (foreground && model.communicationOwner() == owner) previews.kind(entry.previewReference(owner)) else null
                                ChatMessagePreview(chatPreview(chat.latestMessage, kind))
                            },
                            leadingContent = { MemberAvatar(title, peer?.id, model, 44.dp) },
                            trailingContent = {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    Text(relative(chat.latestMessage?.createdAt ?: chat.createdAt),
                                        style = MaterialTheme.typography.labelSmall)
                                    Box {
                                        IconButton(onClick = { menu = "${entry.accountId}/${chat.id}" }, enabled = !mutating) {
                                            Icon(painterResource(R.drawable.ms_more_vert), stringResource(R.string.comm_move))
                                        }
                                        DropdownMenu(expanded = menu == "${entry.accountId}/${chat.id}", onDismissRequest = { menu = null }) {
                                            ChatFolder.entries.filter { it != entry.folder }.forEach { destination ->
                                                DropdownMenuItem(text = { Text(stringResource(destination.label)) }, onClick = {
                                                    menu = null
                                                    mutating = true
                                                    scope.launch {
                                                        try {
                                                            model.communication(owner) { moveFiledChat(owner, entry, destination) }
                                                            page = page?.let { it.copy(items = it.items.filter { row -> (row.accountId to row.chat.id) != (entry.accountId to chat.id) }) }
                                                            controller.inbox = controller.inbox?.let {
                                                                it.copy(items = it.items.filter { row -> (row.accountId to row.chat.id) != (entry.accountId to chat.id) })
                                                            }
                                                        } catch (error: Exception) { fail(error) }
                                                        finally { mutating = false; refresh++ }
                                                    }
                                                })
                                            }
                                        }
                                    }
                                }
                            },
                            modifier = Modifier.fillMaxWidth().testTag("chat-${chat.id}"),
                        ) { Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                        if (index < rows.lastIndex) HorizontalDivider(Modifier.padding(start = 72.dp, end = 16.dp))
                    }
                    val cursor = shownPage?.cursor
                    if (cursor != null && (shownPage?.items?.size ?: 0) < 300) item {
                        TextButton(enabled = !loading, onClick = {
                            loading = true
                            scope.launch {
                                try { load(cursor) }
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
