package com.basstok.app

import android.content.Context
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.OptIn
import androidx.compose.foundation.clickable
import androidx.compose.foundation.background
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import com.basstok.app.api.XmppAccountEndpoint
import com.basstok.app.api.validXmppRoomTitle
import com.basstok.app.model.Asset
import com.basstok.app.model.Chat
import com.basstok.app.model.newMessageEmailAddress
import com.basstok.app.model.DirectRecipientMatch
import com.basstok.app.model.MemberIdentity
import com.basstok.app.model.directRecipientInput
import com.basstok.app.model.Participant
import com.basstok.app.model.SystemLabel
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun InitialAccessScreen(state: InitialAccessState, error: String?, retry: () -> Unit, accounts: () -> Unit) {
    Surface(Modifier.fillMaxSize()) {
        Box(Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
            Column(Modifier.widthIn(max = 480.dp).verticalScroll(rememberScrollState()),
                horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(20.dp)) {
                Text("Basstok", style = MaterialTheme.typography.headlineLarge, fontWeight = FontWeight.Bold)
                if (state == InitialAccessState.Unavailable) {
                    Text(localized("Couldn’t open Basstok"))
                    Text(error ?: localized("Check your connection and try again."), color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Button(onClick = retry, modifier = Modifier.testTag("retry-opening-basstok")) { Text(localized("Try again")) }
                    TextButton(onClick = accounts) { Text(localized("Accounts")) }
                } else {
                    CircularProgressIndicator()
                    Text(localized("Opening Basstok…"))
                }
            }
        }
    }
}

@Composable
internal fun ConnectionScreen(state: AppState, model: BasstokViewModel, openAuthentication: () -> Unit = {}) {
    var otherAccounts by rememberSaveable { mutableStateOf(false) }
    val recent by model.recentBasstoks.collectAsState()
    val saved = recent.firstOrNull { it != "https://basstok.com" }
    Surface(Modifier.fillMaxSize()) {
        Box(Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
            Column(Modifier.widthIn(max = 480.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text("B", style = MaterialTheme.typography.displayMedium, fontWeight = FontWeight.Black, color = MaterialTheme.colorScheme.primary)
                Text("Basstok", style = MaterialTheme.typography.headlineLarge, fontWeight = FontWeight.Bold)
                Text(localized("Messages, calls and documents."), color = MaterialTheme.colorScheme.onSurfaceVariant)
                Button(onClick = {
                    model.connect(saved ?: "https://basstok.com", joinWhenUnsigned = saved == null) {
                        signedIn -> if (!signedIn) openAuthentication()
                    }
                },
                    enabled = !state.busy && !state.refreshing, modifier = Modifier.fillMaxWidth().testTag("start-basstok")) {
                    Text(localized("Start using Basstok"))
                }
                TextButton(onClick = {
                    if (saved == null) otherAccounts = true
                    else model.connect(saved) { signedIn -> if (!signedIn) openAuthentication() }
                },
                    enabled = !state.busy && !state.refreshing, modifier = Modifier.testTag("sign-in-basstok")) { Text(localized("Sign in")) }
                if (state.busy || state.refreshing) CircularProgressIndicator()
                TextButton(onClick = { otherAccounts = !otherAccounts }, enabled = !state.busy && !state.refreshing) {
                    Text(localized("Accounts"))
                }
                if (otherAccounts) BasstokAddressFields(state, model)
                state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        }
    }
}

@Composable
internal fun BasstokAddressFields(state: AppState, model: BasstokViewModel, opened: () -> Unit = {}) {
    var address by rememberSaveable { mutableStateOf("") }
    var creating by remember { mutableStateOf(false) }
    val recent by model.recentBasstoks.collectAsState()
    Text(localized("Open your Account link to sign in or join its community."))
    OutlinedTextField(address, { address = it }, label = { Text(localized("Basstok address")) },
        placeholder = { Text("name.basstok.com") }, singleLine = true,
        modifier = Modifier.fillMaxWidth().testTag("community-address"))
    Button(onClick = { model.connect(address); opened() }, enabled = address.isNotBlank() && !state.busy,
        modifier = Modifier.fillMaxWidth()) {
        if (state.busy) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp) else Text(localized("Continue"))
    }
    if (recent.isNotEmpty()) Text(localized("Your accounts"), style = MaterialTheme.typography.titleSmall)
    recent.forEach { origin ->
        TextButton(onClick = { model.connect(origin); opened() }, enabled = !state.busy) {
            Text(runCatching { java.net.URI(origin).host }.getOrNull() ?: origin)
        }
    }
    TextButton(onClick = { creating = true }) { Text(localized("Add account")) }
    if (creating) CreateBasstokDialog(state, model) { creating = false; if (state.signedIn) opened() }
}

@Composable
internal fun AccountDialog(state: AppState, model: BasstokViewModel, openApps: () -> Unit = {}, openManagement: () -> Unit = {},
    asPage: Boolean = false,
    performPhone: suspend (com.basstok.app.model.AccountPhoneAction) -> com.basstok.app.model.MemberPhone = model::accountPhone,
    close: () -> Unit) {
    var confirmsDeletion by rememberSaveable { mutableStateOf(false) }
    var canManage by remember { mutableStateOf(false) }
    var showBasstoks by remember { mutableStateOf(false) }
    var showPhoneLicenses by remember { mutableStateOf(false) }
    var showPlan by remember { mutableStateOf(false) }
    if (showPlan) {
        AccountPlanScreen(model) { showPlan = false }
        return
    }
    if (showPhoneLicenses) {
        PhoneDependencyNotices { showPhoneLicenses = false }
        return
    }
    if (showBasstoks) {
        AlertDialog(onDismissRequest = { showBasstoks = false }, confirmButton = {},
            dismissButton = { TextButton(onClick = { showBasstoks = false }) { Text(localized("Back")) } },
            title = { Text(localized("Accounts")) }, text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    BasstokAddressFields(state, model, opened = close)
                }
            })
        return
    }
    LaunchedEffect(state.serverUrl, state.memberId, state.accountSafety?.pendingInitialFounder) {
        canManage = false
        if (state.signedIn) {
            try {
                model.managedAccount()
                canManage = true
            }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { /* Management remains unavailable until a current read succeeds. */ }
        }
    }
    val uri = LocalUriHandler.current
    val content: @Composable () -> Unit = {
        Column(Modifier.testTag("account-scroll").verticalScroll(rememberScrollState())
            .padding(if (asPage) 20.dp else 0.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            TextButton(onClick = { model.navigate(Destination.Home); close() }, modifier = Modifier.testTag("open-posts")) { Text(localized("Stories")) }
            if (state.signedIn) {
                androidx.compose.runtime.key(state.serverUrl, state.memberId) { AccountNameFields(model) }
                RecoveryEmailFields(state, model)
                TextButton(onClick = { showPlan = true }, modifier = Modifier.testTag("open-plan")) { Text(localized("Plan")) }
                if (canManage) {
                    TextButton(onClick = openManagement) { Text(localized("Administration")) }
                    TextButton(onClick = openApps) { Text(localized("Apps")) }
                }
                Button(onClick = { model.signOut(); close() }) { Text(localized("Sign out")) }
                NotificationPreferencesFields(model::notificationPreferences, model::saveNotificationPreferences)
                ActivityPushPermissionFields()
                androidx.compose.runtime.key(state.serverUrl, state.memberId) { AccountPhoneFields(performPhone) }
            } else {
                AuthenticationForm(state, model, done = close)
            }
            HorizontalDivider()
            TextButton(onClick = { showBasstoks = true }, modifier = Modifier.testTag("switch-basstok")) { Text(localized("Open another Basstok")) }
            TextButton(onClick = { uri.openUri(BuildConfig.PRIVACY_URL) }) { Text(localized("Privacy policy")) }
            TextButton(onClick = { uri.openUri(BuildConfig.TERMS_URL) }) { Text(localized("Terms of use")) }
            TextButton(onClick = { uri.openUri(BuildConfig.SUPPORT_URL) }) { Text(localized("Support")) }
            TextButton(onClick = { showPhoneLicenses = true }) { Text(localized("Open-source notices")) }
            if (state.signedIn && state.accountSafety?.termsAccepted == false) TextButton(onClick = { model.acceptTerms() }) { Text(localized("Accept current Terms of Use")) }
            if (state.signedIn && !confirmsDeletion) TextButton(onClick = { confirmsDeletion = true }) { Text(localized("Request account deletion"), color = MaterialTheme.colorScheme.error) }
            if (confirmsDeletion) {
                Text(localized("This requests deletion of your membership and associated data in this Account, signs you out, and prevents new sign-in. Other Accounts are not affected. Limited records may be retained for legal, security, safety or dispute obligations."))
                Button(onClick = { model.requestAccountDeletion(); close() }, colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)) { Text(localized("Request account deletion")) }
                TextButton(onClick = { confirmsDeletion = false }) { Text(localized("Cancel")) }
            }
            if (state.signedIn) TextButton(onClick = { uri.openUri(BuildConfig.ACCOUNT_DELETION_URL) }) { Text(localized("About account deletion")) }
        }
    }
    if (asPage) content()
    else AlertDialog(onDismissRequest = close, confirmButton = {},
        dismissButton = { TextButton(onClick = close) { Text(localized("Done")) } },
        modifier = Modifier.safeDrawingPadding().testTag("account-dialog"),
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
        title = if (state.signedIn) {{ Text(localized("Your account")) }} else null, text = content)
}

// — destination text only.
internal fun contentHeading(title: String, body: String): String {
    if (title.isNotEmpty()) return title
    val line = body.trim().lineSequence().firstOrNull().orEmpty()
    if (line.isEmpty()) return localized("Shared attachment")
    val end = line.offsetByCodePoints(0, minOf(96, line.codePointCount(0, line.length)))
    return line.substring(0, end) + if (end < line.length) "…" else ""
}

@Composable
private fun AudienceDot(label: SystemLabel?, modifier: Modifier = Modifier) {
    val color = when (label) {
        SystemLabel.MembersOnly -> MaterialTheme.colorScheme.primary
        SystemLabel.SupportersOnly -> MaterialTheme.colorScheme.tertiary
        SystemLabel.TeamOnly -> MaterialTheme.colorScheme.secondary
        else -> MaterialTheme.colorScheme.onSurfaceVariant
    }
    Box(modifier.size(10.dp).background(color, CircleShape))
}


private val topicPalette = listOf(0xFF3B82F6, 0xFF8B5CF6, 0xFF10B981, 0xFFF59E0B,
    0xFFF43F5E, 0xFF06B6D4, 0xFF6366F1, 0xFFEF4444)

internal fun topicAccent(id: String): Color {
    val hash = id.toByteArray(Charsets.UTF_8).fold(2166136261u) { value, byte ->
        (value xor byte.toUByte().toUInt()) * 16777619u
    }
    return Color(topicPalette[(hash % 8u).toInt()])
}

@Composable
internal fun TopicDot(id: String) {
    Box(Modifier.size(10.dp).background(topicAccent(id), CircleShape))
}

internal fun nativeAudience(labels: List<SystemLabel>): SystemLabel? =
    listOf(SystemLabel.TeamOnly, SystemLabel.SupportersOnly, SystemLabel.MembersOnly).firstOrNull(labels::contains)

@Composable
internal fun newsAudienceName(label: SystemLabel?) = when (label) {
    SystemLabel.MembersOnly -> localized("Members")
    SystemLabel.SupportersOnly -> localized("Supporters and team")
    SystemLabel.TeamOnly -> localized("Team")
    else -> localized("Everyone")
}

@Composable
internal fun NewsAudienceMenu(value: SystemLabel?, change: (SystemLabel?) -> Unit, enabled: Boolean) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        OutlinedButton(onClick = { isOpen = true }, enabled = enabled, modifier = Modifier.testTag("content-audience")) {
            Text(newsAudienceName(value))
            AudienceDot(value, Modifier.padding(start = 10.dp))
        }
        DropdownMenu(isOpen, { isOpen = false }) {
            listOf(null, SystemLabel.MembersOnly, SystemLabel.SupportersOnly, SystemLabel.TeamOnly).forEach { label ->
                DropdownMenuItem(text = { Text(newsAudienceName(label)) }, trailingIcon = { AudienceDot(label) },
                    onClick = { change(label); isOpen = false })
            }
        }
    }
}


@kotlin.OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ContentComposerDialog(
    state: AppState,
    model: BasstokViewModel,
    open: Boolean,
    photoLaunch: Int,
    channelName: String,
    close: () -> Unit,
    published: () -> Unit,
) {
    var title by remember { mutableStateOf("") }
    var showsTitle by remember { mutableStateOf(false) }
    var body by remember { mutableStateOf("") }
    var labels by remember { mutableStateOf(setOf<String>()) }
    var audience by remember { mutableStateOf<SystemLabel?>(null) }
    var files by remember { mutableStateOf<List<Uri>>(emptyList()) }
    var attachmentScope by remember { mutableStateOf<StagedAttachmentScope?>(null) }
    var staging by remember { mutableStateOf(false) }
    var confirmingClose by remember { mutableStateOf(false) }
    var handledPhotoLaunch by remember { mutableIntStateOf(0) }
    val publicationId = remember(title, body, labels, audience, files) { java.util.UUID.randomUUID().toString() }
    DisposableEffect(attachmentScope) {
        val scope = attachmentScope
        onDispose { scope?.let(model::discardStagedAttachmentScope) }
    }
    fun stage(selected: List<Uri>) {
        if (selected == files) return
        val scope = attachmentScope ?: model.beginContentCreateAttachmentScope()?.also { attachmentScope = it }
        if (scope == null) {
            selected.forEach(model::discardUnstagedAttachment)
            return
        }
        staging = true
        model.stageAttachments(scope, selected) { accepted ->
            if (attachmentScope == scope) files = accepted
            staging = false
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(8)) { selected ->
        if (selected.isNotEmpty()) stage((files + selected).distinct())
    }
    val visualMedia = PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)
    LaunchedEffect(open, photoLaunch) {
        if (open && photoLaunch > handledPhotoLaunch) {
            handledPhotoLaunch = photoLaunch
            picker.launch(visualMedia)
        }
    }
    fun reset() {
        title = ""
        showsTitle = false
        body = ""
        labels = emptySet()
        audience = null
        files = emptyList()
        attachmentScope = null
        staging = false
        confirmingClose = false
    }
    if (!open) return
    val canPublish = title.isNotBlank() || body.isNotBlank() || files.isNotEmpty()
    fun dismiss() {
        if (state.busy || staging) return
        if (canPublish || labels.isNotEmpty() || audience != null) confirmingClose = true
        else { reset(); close() }
    }
    val channelFloor = nativeAudience(state.account?.systemLabels.orEmpty())
    val audienceOrder = listOf(null, SystemLabel.MembersOnly, SystemLabel.SupportersOnly, SystemLabel.TeamOnly)
    val effectiveAudience = audienceOrder[maxOf(audienceOrder.indexOf(audience), audienceOrder.indexOf(channelFloor))]
    Dialog(onDismissRequest = ::dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize()) {
            Box(Modifier.fillMaxSize().imePadding(), contentAlignment = Alignment.TopCenter) {
                Column(Modifier.widthIn(max = 680.dp).fillMaxSize().padding(16.dp)) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        IconButton(onClick = ::dismiss, enabled = !state.busy && !staging) {
                            Icon(painterResource(R.drawable.ms_close), localized("Close"))
                        }
                        Text(newsText(R.string.news_new_story), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
                        Button(
                            onClick = {
                                model.publishContent(title, body, labels.toList(), audience, attachmentScope, publicationId) {
                                    reset()
                                    published()
                                }
                            },
                            enabled = canPublish && !state.busy && !staging,
                            modifier = Modifier.testTag("news-publish"),
                        ) { Text(localized("Publish")) }
                    }
                    Column(Modifier.fillMaxWidth().weight(1f).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        Text(channelName, style = MaterialTheme.typography.labelLarge)
                        OutlinedTextField(body, { body = it }, label = { Text(localized("Write a post…")) },
                            minLines = 4, maxLines = 8, enabled = !state.busy,
                            modifier = Modifier.fillMaxWidth().testTag("news-publish-body"))
                        if (showsTitle) {
                            OutlinedTextField(title, { title = it }, label = { Text(localized("Title (optional)")) },
                                enabled = !state.busy, modifier = Modifier.fillMaxWidth().testTag("news-publish-title"))
                        } else TextButton(onClick = { showsTitle = true }) { Text(localized("Add a title")) }
                        OutlinedButton(onClick = { picker.launch(visualMedia) }, enabled = !state.busy && !staging && files.size < 8) {
                            Icon(painterResource(R.drawable.ms_image), null)
                            Spacer(Modifier.width(8.dp))
                            Text(newsText(R.string.news_photo_video))
                        }
                        files.forEachIndexed { index, uri ->
                            ListItem(headlineContent = { Text(newsText(R.string.news_attachment_number).format(index + 1)) },
                                trailingContent = {
                                    IconButton({ stage(files - uri) }, enabled = !state.busy && !staging) {
                                        Icon(painterResource(R.drawable.ms_close), newsText(R.string.news_remove_media))
                                    }
                                })
                        }
                        if (state.labels.isNotEmpty()) {
                            Text(newsText(R.string.news_topics), style = MaterialTheme.typography.labelLarge)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                state.labels.forEach { label ->
                                    FilterChip(label.id in labels,
                                        { labels = if (label.id in labels) labels - label.id else labels + label.id },
                                        { Text(label.name) }, enabled = !state.busy, leadingIcon = { TopicDot(label.id) })
                                }
                            }
                        }
                        Text(localized("Audience"), style = MaterialTheme.typography.labelLarge)
                        NewsAudienceMenu(audience, { audience = it }, !state.busy)
                        if (effectiveAudience != audience) Text(
                            androidx.compose.ui.res.stringResource(R.string.news_channel_limits_audience, newsAudienceName(effectiveAudience)),
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                    }
                }
            }
        }
        if (confirmingClose) AlertDialog(
            onDismissRequest = { confirmingClose = false },
            title = { Text(newsText(R.string.news_save_draft)) },
            confirmButton = { TextButton({ confirmingClose = false; close() }) { Text(newsText(R.string.news_keep_draft)) } },
            dismissButton = { TextButton({ reset(); close() }) { Text(localized("Discard")) } },
        )
    }
}

@Composable
internal fun AssetList(ids: List<String>, state: AppState, model: BasstokViewModel,
    news: NewsPresentation? = null, imageDescription: String? = null) {
    (if (news != null) ids.distinct() else ids).forEach { id ->
        val asset = state.assets[id]
        if (asset == null) {
            Text(localized("Loading attachment…"), style = MaterialTheme.typography.bodySmall)
        } else if (asset.mediaType.startsWith("image/") && news != null) {
            NewsImage(news, news.current, news.current.accountId, NewsMedia(asset.id, asset.mediaType, asset.photoCredit),
                Modifier.fillMaxWidth().aspectRatio(4f / 3f), crop = false, showPhotoCredit = true, imageDescription = imageDescription)
        } else if (news != null && asset.mediaType == "application/pdf") {
            news.client(news.current)?.let { NewsOwnedPdf(it, asset) }
        } else if (asset.mediaType.startsWith("audio/") || asset.mediaType.startsWith("video/")) {
            val access = remember(asset.id, state.serverUrl, state.memberId) { model.assetPlayback(asset.id) }
            NewsMediaPlayer(asset, access) { model.assetPlaybackUnauthorized(access) }
        } else {
            ListItem(
                headlineContent = { Text(asset.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                supportingContent = { Text("${asset.mediaType} · ${asset.size / 1024} KB") },
                leadingContent = { Icon(painterResource(R.drawable.ms_attach_file), null) },
            )
        }
    }
}

@Composable
@OptIn(UnstableApi::class)
internal fun NewsMediaPlayer(asset: Asset, access: com.basstok.app.api.AssetPlayback,
    pauseOnStop: Boolean = false, showName: Boolean = true, unauthorized: () -> Unit = {}) {
    val context = LocalContext.current
    val onUnauthorized by rememberUpdatedState(unauthorized)
    var playbackFailed by remember(asset.id, access) { mutableStateOf(false) }
    val player = remember(asset.id, access) {
        val factory = DefaultHttpDataSource.Factory().setDefaultRequestProperties(access.headers)
        ExoPlayer.Builder(context).setMediaSourceFactory(DefaultMediaSourceFactory(factory)).build().apply {
            addListener(object : Player.Listener {
                override fun onPlayerError(error: PlaybackException) {
                    playbackFailed = true
                    if (error.hasHttpStatus(401)) {
                        onUnauthorized()
                    }
                }
            })
            setMediaItem(MediaItem.fromUri(access.url))
            playWhenReady = false
            prepare()
        }
    }
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    DisposableEffect(player, lifecycle, pauseOnStop) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (pauseOnStop && event == androidx.lifecycle.Lifecycle.Event.ON_STOP) player.pause()
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); player.release() }
    }
    Column(verticalArrangement = Arrangement.spacedBy(4.dp), modifier = Modifier.fillMaxWidth()) {
        AndroidView(
            factory = { androidx.media3.ui.PlayerView(it).apply { this.player = player; useController = true } },
            update = { it.player = player },
            modifier = Modifier.fillMaxWidth().then(if (asset.mediaType.startsWith("video/")) Modifier.aspectRatio(16f / 9f) else Modifier.height(72.dp)),
        )
        if (showName) Text(asset.name, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (pauseOnStop && playbackFailed) Text(newsText(R.string.news_media_unavailable),
            color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
    }
}

private fun Throwable.hasHttpStatus(status: Int): Boolean =
    generateSequence(this) { it.cause }
        .take(8)
        .filterIsInstance<HttpDataSource.InvalidResponseCodeException>()
        .any { it.responseCode == status }

@Suppress("DEPRECATION")
private fun mediaRecorder(context: Context): MediaRecorder =
    if (Build.VERSION.SDK_INT >= 31) MediaRecorder(context) else MediaRecorder()

@Composable
internal fun MediaCaptureButtons(
    captured: (Uri) -> Unit,
    discarded: (Uri) -> Unit,
) {
    val context = LocalContext.current
    var recorder by remember { mutableStateOf<MediaRecorder?>(null) }
    var audioUri by remember { mutableStateOf<Uri?>(null) }
    var videoUri by remember { mutableStateOf<Uri?>(null) }
    var audioFile by remember { mutableStateOf<File?>(null) }
    var videoFile by remember { mutableStateOf<File?>(null) }
    var expanded by remember { mutableStateOf(false) }
    val audioPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) {
            val file = pendingCaptureFile(context, "audio", "m4a")
            audioFile = file
            audioUri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)
            recorder = mediaRecorder(context).apply {
                setAudioSource(MediaRecorder.AudioSource.MIC)
                setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                setAudioChannels(1)
                setAudioEncodingBitRate(96_000)
                setAudioSamplingRate(44_100)
                setOutputFile(file.absolutePath)
                prepare()
                start()
            }
        }
    }
    val videoCapture = rememberLauncherForActivityResult(ActivityResultContracts.CaptureVideo()) { saved ->
        if (saved) {
            videoUri?.let(captured)
            videoFile = null
        } else {
            videoUri?.let(discarded)
            videoFile = null
            videoUri = null
        }
    }
    val cameraPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) {
            val file = pendingCaptureFile(context, "video", "mp4")
            videoFile = file
            videoUri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)
            videoCapture.launch(requireNotNull(videoUri))
        }
    }
    val recordAudio: () -> Unit = {
            if (recorder == null) audioPermission.launch(android.Manifest.permission.RECORD_AUDIO)
            else {
                val completed = runCatching { recorder?.stop() }.isSuccess
                recorder?.release()
                recorder = null
                if (completed) {
                    audioUri?.let(captured)
                    audioFile = null
                } else {
                    audioUri?.let(discarded)
                    audioFile = null
                    audioUri = null
                }
            }
    }
    Box {
        if (recorder != null) IconButton(onClick = recordAudio) { Icon(painterResource(R.drawable.ms_stop_circle_filled), localized("Finish audio recording"), tint = MaterialTheme.colorScheme.error) }
        else IconButton(onClick = { expanded = true }) { Icon(painterResource(R.drawable.ms_more_vert), localized("More attachments")) }
        DropdownMenu(expanded, { expanded = false }) {
            DropdownMenuItem(text = { Text(localized("Record audio")) }, leadingIcon = { Icon(painterResource(R.drawable.ms_mic), null) }, onClick = { expanded = false; recordAudio() })
            DropdownMenuItem(text = { Text(localized("Record video")) }, leadingIcon = { Icon(painterResource(R.drawable.ms_videocam), null) }, onClick = { expanded = false; cameraPermission.launch(android.Manifest.permission.CAMERA) })
        }
    }
    DisposableEffect(Unit) {
        onDispose {
            runCatching { recorder?.stop() }
            recorder?.release()
            if (audioFile != null) audioUri?.let(discarded)
            if (videoFile != null) videoUri?.let(discarded)
        }
    }
}

private const val MaximumSelectedChatParticipants = 31

@Composable
internal fun ChatDialog(
    search: ParticipantSearchState,
    model: BasstokViewModel,
    onEmail: (String) -> Unit,
    close: () -> Unit,
) {
    val state by model.state.collectAsStateWithLifecycle()
    var endpoint by remember(search.context) { mutableStateOf<XmppAccountEndpoint?>(null) }
    var creatingRoom by remember(search.context) { mutableStateOf(false) }
    var roomError by remember(search.context) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(search.context, search.directMatch) {
        val owner = model.communicationOwner() ?: return@LaunchedEffect
        if (search.directMatch == null) return@LaunchedEffect
        try { endpoint = model.prepareEncryptedRoom(owner) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { endpoint = null }
    }
    DisposableEffect(model) {
        onDispose { model.endParticipantSearch() }
    }
    ParticipantSearchDialog(
        search = search,
        onDirect = { match -> model.openDirectRecipient(match, close) },
        onQueryChange = model::updateParticipantSearch,
        phoneContacts = {
            PhoneContactButton(model.sessionEpoch, !state.busy, Modifier.testTag("new-message-contacts"),
                selected = model::updateParticipantSearch)
        },
        onLoadMore = model::loadMoreParticipantSearch,
        onRetry = model::retryParticipantSearch,
        onCreate = { participants, title ->
            model.createChat(participants, title) { close() }
        },
        groupAvailable = endpoint != null,
        groupCreating = creatingRoom,
        groupError = roomError,
        onCreateGroup = { matches, title ->
            val selectedEndpoint = endpoint
            if (selectedEndpoint != null && !creatingRoom) {
                val label = encryptedRoomTitle(title, matches)
                creatingRoom = true
                roomError = false
                scope.launch {
                    try {
                        model.createEncryptedRoom(selectedEndpoint, matches, label)
                        close()
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        roomError = true
                    } finally { creatingRoom = false }
                }
            }
        },
        onEmail = { address ->
            close()
            onEmail(address)
        },
        close = { if (!creatingRoom) close() },
    )
}

@Composable
internal fun ParticipantSearchDialog(
    search: ParticipantSearchState,
    onDirect: (DirectRecipientMatch) -> Unit = {},
    onQueryChange: (String) -> Unit,
    onLoadMore: () -> Unit,
    onRetry: () -> Unit,
    onCreate: (List<String>, String?) -> Unit,
    onEmail: (String) -> Unit,
    phoneContacts: @Composable () -> Unit = {},
    groupAvailable: Boolean = false,
    groupCreating: Boolean = false,
    groupError: Boolean = false,
    onCreateGroup: (List<DirectRecipientMatch>, String) -> Unit = { _, _ -> },
    close: () -> Unit,
) {
    var selected by remember(search.context) {
        mutableStateOf<Map<String, Participant>>(emptyMap())
    }
    var group by remember(search.context) { mutableStateOf<Map<MemberIdentity, DirectRecipientMatch>>(emptyMap()) }
    var title by rememberSaveable(search.context) { mutableStateOf("") }
    val toggle: (Participant) -> Unit = { participant ->
        selected = if (participant.id in selected) {
            selected - participant.id
        } else if (selected.size < MaximumSelectedChatParticipants) {
            selected + (participant.id to participant)
        } else {
            selected
        }
    }
    val density = LocalDensity.current
    val compactHeight = with(density) {
        LocalWindowInfo.current.containerSize.height.toDp() < 600.dp
    }
    val imeVisible = WindowInsets.ime.getBottom(density) > 0
    val resultListMaximumHeight = if (compactHeight || imeVisible) 220.dp else 420.dp
    val exactInput = directRecipientInput(search.query)
    val directInput = exactInput.takeIf { selected.isEmpty() && group.isEmpty() }
    val directMatch = search.directMatch?.takeIf { it.input == directInput }
    val groupMatch = search.directMatch?.takeIf { selected.isEmpty() && it.input == exactInput }
    val emailRecipient = if (selected.isEmpty() && group.isEmpty() && directInput == null) newMessageEmailAddress(search.query) else null
    val phoneInput = selected.isEmpty() && group.isEmpty() && isPhoneRecipientInput(search.query)
    val groupTitle = encryptedRoomTitle(title.trim(), group.values)
    AlertDialog(
        onDismissRequest = close,
        modifier = Modifier.testTag("participant-search-dialog"),
        title = { Text(localized("New message")) }, confirmButton = {
        if (group.isNotEmpty()) Button(
            onClick = { onCreateGroup(group.values.toList(), title.trim()) },
            enabled = groupAvailable && !groupCreating && group.size >= 2 && validXmppRoomTitle(groupTitle),
            modifier = Modifier.testTag("new-encrypted-group"),
        ) { Text(localized("Create encrypted group")) }
        else if (directInput != null) Button(
            onClick = { directMatch?.let(onDirect) },
            enabled = directMatch != null && !search.loading && !search.openingDirect,
            modifier = Modifier.testTag("new-message-direct"),
        ) {
            if (search.openingDirect) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                Spacer(Modifier.width(8.dp))
            }
            Text(localized("Start chat"))
        } else if (!phoneInput) Button(
            onClick = {
                if (emailRecipient != null) onEmail(emailRecipient)
                else onCreate(selected.keys.toList(), title.trim().ifBlank { null })
            },
            enabled = selected.isNotEmpty() || emailRecipient != null,
            modifier = Modifier.testTag(if (emailRecipient == null) "start-chat" else "new-message-email"),
        ) { Text(localized(if (emailRecipient == null) "Start chat" else "Write an email")) }
    }, dismissButton = { TextButton(onClick = close) { Text(localized("Cancel")) } }, text = {
        LazyColumn(
            Modifier.heightIn(max = resultListMaximumHeight)
                .testTag("participant-search-list"),
        ) {
            item {
                OutlinedTextField(
                    value = search.query,
                    onValueChange = onQueryChange,
                    enabled = !groupCreating,
                    label = { Text(localized("To")) },
                    placeholder = { Text(localized("Name, email or phone number")) },
                    singleLine = true,
                    isError = search.queryTooLong,
                    modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp)
                        .testTag("participant-search-field"),
                )
            }
            if (selected.isEmpty()) item { phoneContacts() }
            if (selected.isEmpty() && group.isEmpty() && search.query.isEmpty()) item {
                TextButton(
                    onClick = { onCreate(emptyList(), null) },
                    modifier = Modifier.testTag("message-yourself"),
                ) { Text(localized("Message yourself")) }
                Text(
                    localized("Keep messages and documents just for yourself. Adding someone later shares only future activity."),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            if (group.isNotEmpty()) item {
                Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    group.values.forEach { added ->
                        FilterChip(selected = true, onClick = { group = group - added.member },
                            enabled = !groupCreating, label = { Text(added.displayName) },
                            modifier = Modifier.testTag("group-recipient-${added.member.accountId}"))
                    }
                }
                if (group.size < 2) Text(localized("Add another person to start a group."),
                    style = MaterialTheme.typography.bodySmall)
            }
            if (groupAvailable && groupMatch != null && groupMatch.member !in group) item {
                ListItem(headlineContent = { Text(groupMatch.displayName) },
                    supportingContent = { Text(groupMatch.input.value) },
                    modifier = Modifier.testTag("direct-recipient-result"),
                    trailingContent = {
                        TextButton(enabled = !groupCreating && group.size < MaximumSelectedChatParticipants,
                            onClick = {
                                group = group + (groupMatch.member to groupMatch)
                                onQueryChange("")
                            }, modifier = Modifier.testTag("add-encrypted-group-recipient")) {
                            Text(localized("Add to group"))
                        }
                    })
            }
            if (groupError && group.isNotEmpty()) item {
                Text(localized("Couldn’t finish creating the group. Try again."),
                    color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(vertical = 8.dp))
            }
            if (selected.isNotEmpty()) item {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        localized("Selected ({0}/{1})", selected.size, MaximumSelectedChatParticipants),
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Row(
                        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        selected.values.forEach { participant ->
                            FilterChip(
                                selected = true,
                                onClick = { toggle(participant) },
                                label = { Text(participant.displayName) },
                                modifier = Modifier.testTag("selected-participant-${participant.id}"),
                            )
                        }
                    }
                }
            }
            if (selected.size > 1 || group.size > 1) item {
                OutlinedTextField(
                    title,
                    { title = it },
                    label = { Text(localized("Group name (optional)")) },
                    enabled = !groupCreating,
                    isError = group.size > 1 && !validXmppRoomTitle(groupTitle),
                    modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp),
                )
            }
            when {
                directMatch != null && !groupAvailable -> item {
                    ListItem(
                        headlineContent = { Text(directMatch.displayName) },
                        supportingContent = { Text(directMatch.input.value) },
                        modifier = Modifier.testTag("direct-recipient-result"),
                    )
                }
                exactInput != null && search.directProblem != null && selected.isEmpty() -> item {
                    val problem = search.directProblem
                    if (problem == DirectRecipientProblem.Retry)
                        ParticipantSearchError(localized("Couldn’t look up this recipient. Try again."), onRetry)
                    else Text(when (problem) {
                        DirectRecipientProblem.Unknown -> localized("No Basstok account found for this recipient.")
                        DirectRecipientProblem.Ambiguous -> localized("This recipient matches more than one Basstok account.")
                        DirectRecipientProblem.EncryptedUnavailable -> stringResource(R.string.secure_chat_access_unavailable)
                        else -> localized("This recipient is unavailable.")
                    }, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(vertical = 12.dp).testTag("direct-recipient-unavailable"))
                }
                selected.isNotEmpty() && exactInput != null -> Unit
                phoneInput && directInput == null -> item {
                    Text(localized("Use international format, including +1, +595 or +49."),
                        style = MaterialTheme.typography.bodySmall,
                        modifier = Modifier.testTag("new-message-phone-country"))
                }
                emailRecipient != null -> item {
                    Text(localized("Email"), color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                search.query.isEmpty() && group.isEmpty() -> item {
                    Text(
                        localized("Enter a name, email address or international phone number."),
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(vertical = 12.dp),
                    )
                }
                search.queryTooLong -> item {
                    Text(
                        localized("Search is too long. Use a shorter name."),
                        color = MaterialTheme.colorScheme.error,
                        modifier = Modifier.padding(vertical = 12.dp)
                            .testTag("participant-search-query-too-long"),
                    )
                }
                search.loading -> item {
                    Row(
                        Modifier.fillMaxWidth().padding(vertical = 16.dp)
                            .testTag("participant-search-loading"),
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
                        Text(localized("Searching…"))
                    }
                }
                search.error != null && search.participants.isEmpty() -> item {
                    ParticipantSearchError(search.error, onRetry)
                }
                search.searched && search.participants.isEmpty() -> item {
                    Text(
                        if (search.nextOffset == null) {
                            localized("No people found. Try another name.")
                        } else {
                            localized("No matches in this part of the community.")
                        },
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(vertical = 12.dp)
                            .testTag("participant-search-empty"),
                    )
                }
            }
            items(search.participants.takeIf { group.isEmpty() }.orEmpty(), key = Participant::id) { participant ->
                val checked = participant.id in selected
                val enabled = checked || selected.size < MaximumSelectedChatParticipants
                ListItem(
                    headlineContent = { Text(participant.displayName) },
                    leadingContent = {
                        Checkbox(
                            checked = checked,
                            onCheckedChange = null,
                            enabled = enabled,
                        )
                    },
                    modifier = Modifier.toggleable(
                        value = checked,
                        enabled = enabled,
                        role = Role.Checkbox,
                        onValueChange = { toggle(participant) },
                    )
                        .testTag("participant-result-${participant.id}"),
                )
            }
            if (search.error != null && search.participants.isNotEmpty()) item {
                ParticipantSearchError(search.error, onRetry)
            }
            if (search.loadingMore) item {
                Row(
                    Modifier.fillMaxWidth().padding(vertical = 12.dp)
                        .testTag("participant-search-loading-more"),
                    horizontalArrangement = Arrangement.Center,
                ) {
                    CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
                }
            } else if (search.nextOffset != null && search.error == null) item {
                TextButton(
                    onClick = onLoadMore,
                    modifier = Modifier.fillMaxWidth().testTag("participant-search-more"),
                ) { Text(localized("Search more people")) }
            }
        }
    })
}

private fun encryptedRoomTitle(title: String, matches: Collection<DirectRecipientMatch>): String {
    if (title.isNotBlank()) return title
    return matches.joinToString(", ") { it.displayName }.takeIf(::validXmppRoomTitle) ?: localized("Encrypted group")
}

@Composable
private fun ParticipantSearchError(message: String, retry: () -> Unit) {
    Column(
        Modifier.fillMaxWidth().padding(vertical = 12.dp)
            .testTag("participant-search-error"),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(message, color = MaterialTheme.colorScheme.error)
        TextButton(onClick = retry) { Text(localized("Try again")) }
    }
}

@Composable
internal fun SafetyActionsMenu(
    reportLabel: String,
    onReport: () -> Unit,
    onBlock: (() -> Unit)? = null,
) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }) { Icon(painterResource(R.drawable.ms_more_vert), localized("More actions")) }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            DropdownMenuItem(
                text = { Text(reportLabel) },
                leadingIcon = { Icon(painterResource(R.drawable.ms_report), null) },
                onClick = { open = false; onReport() },
            )
            if (onBlock != null) DropdownMenuItem(
                text = { Text(localized("Block Member")) },
                leadingIcon = { Icon(painterResource(R.drawable.ms_block), null) },
                onClick = { open = false; onBlock() },
            )
        }
    }
}

private fun pendingCaptureFile(context: Context, prefix: String, suffix: String): File =
    File(context.filesDir, "Basstok/PendingAssets/$prefix-${System.currentTimeMillis()}.$suffix")
        .apply { parentFile?.mkdirs() }
