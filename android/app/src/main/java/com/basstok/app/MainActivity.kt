package com.basstok.app

import kotlinx.coroutines.flow.first















import android.os.Bundle
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.platform.LocalUriHandler
import androidx.activity.ComponentActivity
import androidx.activity.enableEdgeToEdge
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.material3.*
import androidx.compose.material3.adaptive.ExperimentalMaterial3AdaptiveApi
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfoV2
import androidx.compose.material3.adaptive.layout.calculatePaneScaffoldDirective
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteItem
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffoldDefaults
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteType
import androidx.compose.runtime.*
import androidx.compose.runtime.retain.retain
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.LifecycleStartEffect
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.viewmodel.compose.viewModel
import com.basstok.app.model.*
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.callingLines
import com.basstok.app.secure.XmppChatSelection
import com.basstok.app.secure.XmppRoomSelection
import java.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal data class DeepLinkRequest(val sequence: Long, val uri: Uri)
internal data class ActivityPushRequest(val sequence: Long, val tap: ActivityPushTap)

class MainActivity : ComponentActivity() {
    private val deepLink = mutableStateOf<DeepLinkRequest?>(null)
    private var deepLinkSequence = 0L
    private val activityPush = mutableStateOf<ActivityPushRequest?>(null)

    private fun receiveDeepLink(intent: Intent?) {
        ActivityPushRuntime.takeTap(intent)?.let {
            deepLink.value = null
            activityPush.value = ActivityPushRequest(++deepLinkSequence, it)
            return
        }
        intent?.data?.let { uri ->
            activityPush.value = null
            deepLink.value = DeepLinkRequest(++deepLinkSequence, uri)
            if (uri.scheme == "https") intent.data = null
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        receiveDeepLink(intent)
        lifecycleScope.launch {
            withContext(Dispatchers.IO) { PhoneRuntime.get(applicationContext) }
            setContent { BasstokTheme { BasstokApp(deepLink.value, activityPush.value, { sequence ->
                if (activityPush.value?.sequence == sequence) activityPush.value = null
            }) } }
        }
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receiveDeepLink(intent)
    }
}

private data class DestinationItem(val value: Destination, val label: Int, val icon: Int, val selectedIcon: Int, val tag: String)

private val primaryDestinations = listOf(
    DestinationItem(Destination.Communities, R.string.news_tab, R.drawable.ms_article, R.drawable.ms_article_filled, "destination-news"),
    DestinationItem(Destination.Messages, R.string.shell_messages, R.drawable.ms_chat_bubble, R.drawable.ms_chat_bubble_filled, "destination-messages"),
    DestinationItem(Destination.Calls, R.string.shell_phone, R.drawable.ms_call, R.drawable.ms_call_filled, "destination-calls"),
    DestinationItem(Destination.Email, R.string.shell_email, R.drawable.ms_mail, R.drawable.ms_mail_filled, "destination-email"),
    DestinationItem(Destination.You, R.string.shell_account, R.drawable.ms_account_circle, R.drawable.ms_account_circle_filled, "account-button"),
)

private fun Destination.primaryTab(): Destination = when (this) {
    Destination.Basstok, Destination.Home, Destination.Communities, Destination.Search -> Destination.Communities
    Destination.Activity -> Destination.Messages
    Destination.Contacts -> Destination.You
    else -> this
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3AdaptiveApi::class)
@Composable
internal fun BasstokApp(
    deepLink: DeepLinkRequest? = null,
    activityPush: ActivityPushRequest? = null,
    consumeActivityPush: (Long) -> Unit = {},
    model: BasstokViewModel = viewModel(),
    officialNewsClient: BasstokApi? = null,
    nearbyLocationReader: suspend (Context) -> NearbyNewsFix? = ::readNearbyNewsFix,
) {
    val state by model.state.collectAsStateWithLifecycle()
    val secureSelection by model.secureChat.collectAsStateWithLifecycle()
    val roomSelection by model.secureRoom.collectAsStateWithLifecycle()
    val sessionEpoch by model.sessionEpoch.collectAsStateWithLifecycle()
    val callLaunch by model.callLaunch.collectAsStateWithLifecycle()
    val participantSearch by model.participantSearch.collectAsStateWithLifecycle()
    val activityPushReady by model.activityPushReady.collectAsStateWithLifecycle()
    val initialAccess by model.initialAccess.collectAsStateWithLifecycle()
    LaunchedEffect(activityPushReady) {
        if (activityPushReady) model.startUsingBasstok(openingLink = deepLink != null || activityPush != null)
    }
    LaunchedEffect(activityPush?.sequence, activityPushReady) {
        val request = activityPush ?: return@LaunchedEffect
        if (!activityPushReady) return@LaunchedEffect
        model.state.first { !it.busy }
        try { model.openActivityPush(request.tap) }
        finally { consumeActivityPush(request.sequence) }
    }
    var recoveryLink by remember { mutableStateOf<RecoveryLink?>(null) }
    var emailSignInLink by remember { mutableStateOf<Pair<EmailSignInLink, Boolean>?>(null) }
    var founderLink by remember { mutableStateOf<FounderLink?>(null) }
    LaunchedEffect(deepLink?.sequence) {
        recoveryLink = deepLink?.uri?.toString()?.let(RecoveryLink::parse)
        emailSignInLink = deepLink?.uri?.toString()?.let(EmailSignInLink::parse)?.let { link ->
            val forCopy = model.handlesCustodyEmailSignIn(link)
            (link to forCopy).takeIf { forCopy || managedAuthenticationOrigin(link.origin) != null }
        }
        founderLink = deepLink?.uri?.toString()?.let(FounderLink::parse)
    }
    emailSignInLink?.let { (link, forCopy) ->
        EmailSignInLinkDialog(link, state, model, forCopy = forCopy) { emailSignInLink = null }
    }
    founderLink?.let { FounderLinkDialog(it, state, model) { founderLink = null } }
    LifecycleStartEffect(model) {
        model.setForeground(true)
        onStopOrDispose { model.setForeground(false) }
    }
    LaunchedEffect(deepLink?.sequence, state.connected) {
        if (deepLink != null && state.connected) model.handleDeepLink(deepLink.uri)
    }
    PhoneCleanupNotice(model)
    var accountOpen by remember { mutableStateOf(false) }
    if (initialAccess != InitialAccessState.Ready) {
        InitialAccessScreen(initialAccess, state.error, { model.startUsingBasstok() }, { model.openAccountChooser() })
        return
    }
    if (state.phoneVerificationRequired) {
        PhoneVerificationScreen(model)
        return
    }
    var openingAccount by remember { mutableStateOf(!state.connected) }
    if (state.signedIn) openingAccount = false
    if (!state.connected || openingAccount && !state.signedIn ||
        (state.initialPersonalWelcomeAwaitingTerms && model.personalPhoneEntry.reviewingTerms)) {
        NativeAccountEntry(state, model, invitation = deepLink?.uri?.toString()?.let(AccountInvitation::parse))
        recoveryLink?.let { RecoveryLinkDialog(it, state, model) { recoveryLink = null } }
        return
    }
    var appsOpen by remember { mutableStateOf(false) }
    var managementOpen by remember { mutableStateOf(false) }
    var contentComposerOpen by remember(sessionEpoch, state.memberId) { mutableStateOf(false) }
    var photoLaunch by remember(sessionEpoch, state.memberId) { mutableIntStateOf(0) }
    var chatOpen by remember { mutableStateOf(false) }
    var phoneNumber by rememberSaveable(sessionEpoch) { mutableStateOf("") }
    val canParticipate = state.signedIn
    val accountId = requireNotNull(state.resolvedAccountId)
    val news = remember(model, sessionEpoch, accountId, state.memberId, state.serverUrl, officialNewsClient) {
        NewsPresentation(NewsSource.Current(accountId), state.memberId, model.newsClient(), model::savedNewsClients,
            officialNewsClient ?: newOfficialNewsClient())
    }
    val initialWelcomeReady = state.initialPersonalWelcomeReady
    val officialChannel = NewsScreen.Channel(NewsSource.Official)
    val newsFeedState = key(news) { rememberSaveableStateHolder() }
    var newsScreen by remember(news) {
        mutableStateOf<NewsScreen>(if (initialWelcomeReady && deepLink == null && activityPush == null)
            officialChannel else NewsScreen.Today)
    }
    var openingStoryId by remember(news) { mutableStateOf<String?>(null) }
    var newsDetails by remember(news) { mutableStateOf(false) }
    var findChannels by remember(news) { mutableStateOf(false) }
    var connectWebsite by remember(news) { mutableStateOf(false) }
    var newsRefresh by remember(news) { mutableIntStateOf(0) }
    var callingIdentity by remember(news) { mutableStateOf<CallingAccess?>(null) }
    val communicationOwner = model.communicationOwner()
    val communicationFence = model.presentationAuthorityFence()
    val nearbyOwner = model.nearbyNewsOwner()
    val nearbyToday = nearbyOwner != null && state.destination == Destination.Communities && newsScreen == NewsScreen.Today
    val nearbyActive = nearbyToday && !accountOpen && !appsOpen && !managementOpen && !contentComposerOpen &&
        !chatOpen && !newsDetails && !findChannels && !connectWebsite && callLaunch == null &&
        recoveryLink == null && emailSignInLink == null && founderLink == null
    val nearbyPage = if (nearbyActive) news.feeds[news.current]?.takeUnless { it.failed || state.offline }?.page?.let { page ->
        page.copy(stories = visibleNewsStories(news, news.current, page, state))
    } else null
    val nearby = rememberNearbyNews(model, nearbyOwner, communicationFence, nearbyActive,
        nearbyOwner?.let { hasNearbyNewsMetadata(nearbyPage, it.accountId, state.labels) } == true, nearbyLocationReader)
    val personalEmail = retain(communicationOwner, communicationFence) { PersonalEmailController() }
    val phoneJourney = remember(communicationOwner, communicationFence) { PhoneJourneyController() }
    val chatInbox = remember(communicationOwner, communicationFence) { ChatInboxController() }
    var emailRecipient by remember(communicationOwner, communicationFence) { mutableStateOf<String?>(null) }
    var openKeypad by remember(communicationOwner, communicationFence) { mutableStateOf(false) }
    val communicationSelections = retain(communicationOwner, communicationFence) {
        mutableStateMapOf<Destination, Int>()
    }
    val selectedTab = state.destination.primaryTab()
    val managedCalling = callingIdentity == CallingAccess.Ready || callingIdentity == CallingAccess.Sponsored
    val hasPhone = canParticipate && (managedCalling || callingIdentity == CallingAccess.Unavailable || phoneJourney.lines.orEmpty().isNotEmpty())
    val showEmail = canParticipate && (managedCalling || callingIdentity == CallingAccess.Unavailable)
    val destinations = primaryDestinations.filter {
        when (it.value) {
            Destination.Calls -> hasPhone
            Destination.Email -> showEmail
            else -> true
        }
    }
    LifecycleStartEffect(news) {
        newsRefresh++
        onStopOrDispose { }
    }
    LaunchedEffect(news, phoneJourney, newsRefresh) {
        val owner = communicationOwner ?: return@LaunchedEffect
        if (canParticipate) callingIdentity = phoneJourney.readMember(model, owner, communicationFence) {
            news.callingAccess(callingIdentity)
        }
    }
    LaunchedEffect(communicationOwner, communicationFence, newsRefresh) {
        val owner = communicationOwner ?: return@LaunchedEffect
        try { phoneJourney.lines = phoneJourney.readMember(model, owner, communicationFence) {
            model.communication(owner) { callingLines(owner) }
        } }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (failure.newsAccessClosed()) phoneJourney.lines = null
        }
    }
    LaunchedEffect(news, selectedTab, newsRefresh) {
        if (selectedTab == Destination.Communities) news.refresh()
    }
    LaunchedEffect(news, initialWelcomeReady, newsScreen, deepLink?.sequence, activityPush?.sequence, callLaunch) {
        if (!initialWelcomeReady) return@LaunchedEffect
        if (deepLink != null || activityPush != null || callLaunch != null) {
            model.cancelInitialPersonalWelcome(communicationFence)
            if (newsScreen == officialChannel) newsScreen = defaultNewsScreen(news.confirmedEmpty)
            return@LaunchedEffect
        }
        if (newsScreen != officialChannel) return@LaunchedEffect
        if (news.feeds[NewsSource.Official]?.page == null || news.feeds[NewsSource.Official]?.failed == true)
            news.load(NewsSource.Official)
        snapshotFlow { news.feeds[NewsSource.Official]?.loading == true }.first { !it }
        // Both the exact admitted owner and the untouched foreground route
        // must survive the anonymous source read.
        if (!model.initialPersonalWelcomeIsCurrent(communicationFence) || newsScreen != officialChannel)
            return@LaunchedEffect
        val target = initialOfficialWelcome(news.feeds[NewsSource.Official])
        if (target == null) {
            model.cancelInitialPersonalWelcome(communicationFence)
            newsScreen = defaultNewsScreen(news.confirmedEmpty)
        } else newsScreen = target
    }
    val selectedChannel = (newsScreen as? NewsScreen.Channel)?.source
    LaunchedEffect(news, selectedChannel, selectedTab, initialWelcomeReady) {
        if (!initialWelcomeReady && selectedTab == Destination.Communities && selectedChannel != null &&
            news.feeds[selectedChannel]?.page == null) news.load(selectedChannel)
    }
    fun reenterCommunication(destination: Destination) {
        // StateFlow destination collection can trail this UI action by a frame.
        // Only re-key the chosen route, never restart the departing owner view.
        if (destination in setOf(Destination.Messages, Destination.Email, Destination.Calls))
            communicationSelections[destination] = (communicationSelections[destination] ?: 0) + 1
    }
    fun selectTab(destination: Destination) {
        when (destination) {
            Destination.Communities -> {
                newsScreen = defaultNewsScreen(news.confirmedEmpty)
                openingStoryId = null
                newsRefresh++
            }
            Destination.Messages -> if (state.selectedChat != null || secureSelection != null) model.back()
            Destination.Calls -> openKeypad = false
            else -> Unit
        }
        if (destination != Destination.Email) emailRecipient = null
        reenterCommunication(destination)
        model.navigate(destination)
    }
    fun openNewsStory(source: NewsSource, page: NewsPage, story: NewsStory) {
        model.cancelInitialPersonalWelcome(communicationFence)
        if (source == news.current) {
            openingStoryId = story.summary.id
            model.openContent(story.summary.id)
        } else newsScreen = NewsScreen.Story(source, page.channel.accountId, story.summary.id, newsScreen)
    }
    fun backInNews() {
        model.cancelInitialPersonalWelcome(communicationFence)
        when {
            state.destination == Destination.Search -> model.navigate(Destination.Communities)
            state.destination == Destination.Home -> {
                openingStoryId = null
                model.back()
                model.navigate(Destination.Communities)
            }
            newsScreen == NewsScreen.Following -> model.backToMessages()
            else -> newsScreen = when (val screen = newsScreen) {
                is NewsScreen.Story -> screen.from
                is NewsScreen.Website -> screen.from
                NewsScreen.Today, is NewsScreen.Channel -> NewsScreen.Following
                NewsScreen.Following -> screen
            }
        }
    }
    BackHandler(state.destination != Destination.Messages || state.selectedChat != null || secureSelection != null) {
        when {
            selectedTab == Destination.Communities -> backInNews()
            state.destination == Destination.Contacts -> model.navigate(Destination.You)
            else -> model.back()
        }
    }
    LaunchedEffect(sessionEpoch, state.memberId, canParticipate) {
        // Composer/call state is principal-scoped and intentionally never
        // survives an authorization transition, even when the replacement
        // principal happens to have the same Member identity.
        contentComposerOpen = false
        chatOpen = false
        model.dismissCall()
        appsOpen = false
        managementOpen = false
    }
    LaunchedEffect(sessionEpoch, state.memberId, canParticipate) {
        val memberId = state.memberId
        if (!canParticipate || memberId == null) return@LaunchedEffect
        suspend fun refreshIncoming() {
            if (model.callLaunch.value != null) return
            val incoming = runCatching { model.calls() }.getOrNull()?.firstOrNull { call ->
                call.status == CallStatus.Ringing && call.endpointState == CallEndpointState.unjoined && call.participants.any {
                    it.memberId == memberId && !it.joined
                }
            }
            if (incoming != null) model.presentCall(AndroidCallLaunch.Answer(incoming))
        }
        while (currentCoroutineContext().isActive) {
            refreshIncoming()
            try { model.observeCallEvents(memberId) { refreshIncoming() } }
            catch (_: CancellationException) { return@LaunchedEffect }
            catch (_: Throwable) { delay(3_000) }
        }
    }
    val openContentComposer: (Boolean) -> Unit = { withPhotos ->
        if (canParticipate) {
            contentComposerOpen = true
            if (withPhotos) photoLaunch++
        } else accountOpen = true
    }
    val openChat = {
        if (canParticipate) {
            model.beginParticipantSearch()
            chatOpen = true
        } else {
            accountOpen = true
        }
    }
    val snackbar = remember { SnackbarHostState() }
    val activationRequested by model.founderActivationRequested.collectAsStateWithLifecycle()
    LaunchedEffect(state.error, state.notice, accountOpen, contentComposerOpen, activationRequested, recoveryLink, emailSignInLink, founderLink) {
        if (contentComposerOpen || accountOpen || activationRequested || recoveryLink != null || emailSignInLink != null || founderLink != null) return@LaunchedEffect
        (state.error ?: state.notice)?.let { snackbar.showSnackbar(it) }
        model.consumeMessages()
    }
    val adaptiveInfo = currentWindowAdaptiveInfoV2()
    val recommendedNavigation = NavigationSuiteScaffoldDefaults.navigationSuiteType(adaptiveInfo)
    // The stock narrow labels break words at enlarged system font sizes.
    // Prefer the native expanded rail on wide windows; otherwise use the
    // stock icon-only item variant with complete localized accessibility names.
    val enlargedText = LocalDensity.current.fontScale >= 1.5f
    val navigationType = if (enlargedText &&
        recommendedNavigation == NavigationSuiteType.WideNavigationRailCollapsed &&
        calculatePaneScaffoldDirective(adaptiveInfo).maxHorizontalPartitions > 1)
        NavigationSuiteType.WideNavigationRailExpanded else recommendedNavigation
    val iconOnly = enlargedText && navigationType != NavigationSuiteType.WideNavigationRailExpanded
    NavigationSuiteScaffold(
        modifier = Modifier.fillMaxSize(),
        navigationSuiteType = navigationType,
        navigationItems = {
            destinations.forEach { item ->
                val selected = selectedTab == item.value
                val label = newsText(item.label)
                NavigationSuiteItem(
                    selected = selected,
                    onClick = { selectTab(item.value) },
                    icon = { Icon(painterResource(if (selected) item.selectedIcon else item.icon), if (iconOnly) label else null) },
                    label = if (iconOnly) null else {{ Text(label) }},
                    navigationSuiteType = navigationType,
                    modifier = Modifier.testTag(item.tag),
                )
            }
        },
    ) {
        val newsListRoot = state.destination == Destination.Communities &&
            (newsScreen == NewsScreen.Today || newsScreen == NewsScreen.Following)
        val newsScroll = key(news, newsScreen) {
            if (newsListRoot) TopAppBarDefaults.exitUntilCollapsedScrollBehavior() else null
        }
        Scaffold(
            modifier = if (newsScroll != null) Modifier.nestedScroll(newsScroll.nestedScrollConnection) else Modifier,
            topBar = {
                // The owned communication screens and detail panes supply their own
                // stock app bars. Scaffold supplies the system inset even without one.
                val ownsBar = state.destination == Destination.Search ||
                    state.destination in setOf(Destination.Email, Destination.Calls, Destination.You) && canParticipate ||
                    state.destination == Destination.Messages &&
                        (communicationOwner != null || state.selectedChat != null || secureSelection != null)
                if (!ownsBar) {
                    val titleContent: @Composable () -> Unit = {
                        val title = if (selectedTab != Destination.Communities) screenTitle(state)
                        else if (state.destination == Destination.Home) newsText(R.string.news_story)
                        else when (val screen = newsScreen) {
                            NewsScreen.Today -> newsText(R.string.news_today)
                            NewsScreen.Following -> newsText(R.string.news_following)
                            is NewsScreen.Channel -> news.feeds[screen.source]?.page?.channel?.name
                                ?: if (screen.source == NewsSource.Official) "Basstok Inc." else state.account?.name.orEmpty()
                            is NewsScreen.Story -> newsText(R.string.news_story)
                            is NewsScreen.Website -> screen.link.name
                        }
                        Text(title, maxLines = if (newsScroll != null) 2 else 1, overflow = TextOverflow.Ellipsis)
                    }
                    val navigation: @Composable () -> Unit = {
                        if (selectedTab == Destination.Communities &&
                            (newsScreen != NewsScreen.Following || state.destination != Destination.Communities)) {
                            IconButton(onClick = ::backInNews, modifier = Modifier.testTag("news-back")) {
                                Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                            }
                        } else if (state.destination == Destination.Contacts || state.destination == Destination.Activity) {
                            IconButton(onClick = {
                                if (state.destination == Destination.Contacts) model.navigate(Destination.You) else model.back()
                            }) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
                        } else if (state.destination == Destination.Messages) {
                            IconButton(onClick = { model.navigate(Destination.Activity) }, modifier = Modifier.testTag("open-activity")) {
                                BadgedBox(badge = { if (state.notifications.any { !it.read }) Badge() }) {
                                    Icon(painterResource(R.drawable.ms_notifications), localized("Activity"))
                                }
                            }
                        }
                    }
                    val actions: @Composable RowScope.() -> Unit = {
                        if (state.destination == Destination.Communities && newsScreen !is NewsScreen.Story)
                            IconButton(onClick = { model.navigate(Destination.Search) }) { Icon(painterResource(R.drawable.ms_search), localized("Search")) }
                        if (nearbyToday) NearbyNewsMenu(nearby)
                        if (state.destination == Destination.Messages)
                            CommunicationComposeButton(localized("New message"), openChat, Modifier.testTag("messages-compose"))
                    }
                    if (newsScroll != null) MediumFlexibleTopAppBar(title = titleContent, navigationIcon = navigation,
                        actions = actions, scrollBehavior = newsScroll, modifier = Modifier.testTag("news-root-app-bar"))
                    else TopAppBar(title = titleContent, navigationIcon = navigation, actions = actions)
                }
            },
            snackbarHost = { SnackbarHost(snackbar) },
        ) { padding ->
            Column(Modifier.fillMaxSize().padding(padding).consumeWindowInsets(padding),
                horizontalAlignment = Alignment.CenterHorizontally) {
                if (state.offline) AssistChip(
                    onClick = model::refresh,
                    label = { Text(localized("Offline · tap to retry")) },
                    modifier = Modifier.align(Alignment.CenterHorizontally)
                        .padding(horizontal = 12.dp, vertical = 4.dp),
                )
                // A single reading/form column is not a list-detail destination.
                // Limit its line length on large windows, not the window layout itself.
                val singlePane = state.destination in setOf(Destination.Calls,
                    Destination.You, Destination.Contacts, Destination.Activity)
                Box(Modifier.then(if (singlePane) Modifier.widthIn(max = 760.dp) else Modifier)
                    .fillMaxWidth().weight(1f)) {
                    when (state.destination) {
                        Destination.Basstok, Destination.Communities, Destination.Home, Destination.Search -> NewsWorkspace(
                            news, newsScreen, state, model, newsFeedState, openingStoryId, showEmail, ::openNewsStory, {
                                model.cancelInitialPersonalWelcome(communicationFence)
                                newsScreen = it
                            },
                            openContentComposer, { newsDetails = true }, { findChannels = true },
                            { accountOpen = true }, { snackbar.showSnackbar(it) }, nearby.fix, back = ::backInNews,
                            initialWelcomeResult = if (initialWelcomeReady) { target, available ->
                                if (target == newsScreen && target.source == NewsSource.Official &&
                                    target.id == OfficialWelcomeStoryId &&
                                    model.initialPersonalWelcomeIsCurrent(communicationFence)) {
                                    model.cancelInitialPersonalWelcome(communicationFence)
                                    if (!available) newsScreen = defaultNewsScreen(news.confirmedEmpty)
                                }
                            } else null,
                        )
                        Destination.Email -> if (communicationOwner != null) {
                            key(communicationOwner, communicationFence, communicationSelections[Destination.Email] ?: 0) {
                                PersonalEmail(model, communicationOwner, personalEmail, emailRecipient,
                                    onRecipientConsumed = { emailRecipient = null }, onBack = model::backToMessages)
                            }
                        }
                        Destination.You -> if (canParticipate) {
                            NativeAccountPage(state, model, isCommunity = callingIdentity?.let { it == CallingAccess.Community },
                                advertisedCallerId = callingIdentity == CallingAccess.Sponsored,
                                openContacts = { model.navigate(Destination.Contacts) },
                                openAdministration = { managementOpen = true },
                                additions = mapOf(
                                    AccountAddition.Basstok to { findChannels = true },
                                    AccountAddition.XenForo to { connectWebsite = true },
                                ))
                        } else ConnectionScreen(state, model) { accountOpen = true }
                        Destination.Messages -> key(communicationOwner, communicationFence, communicationSelections[Destination.Messages] ?: 0) {
                            // A compact canonical pane can leave composition while its
                            // detail is visible. Keep this exact route's field, selection,
                            // accepted result page and collapse motion outside that pane.
                            val folder = remember { mutableStateOf<ChatFolder?>(ChatFolder.Inbox) }
                            val field = remember { TextFieldState() }
                            val query = field.text.toString().trim()
                            val selection = folder.value to query
                            val search = key(folder.value) { rememberSearchBarState() }
                            val searchScope = rememberCoroutineScope()
                            val page = remember(selection) {
                                mutableStateOf<FiledChats?>(if (folder.value == ChatFolder.Inbox && query.isEmpty()) chatInbox.inbox else null)
                            }
                            MessagesSurface(state, secureSelection?.takeIf {
                                it.fence == model.presentationAuthorityFence() && communicationOwner != null
                            }, roomSelection?.takeIf {
                                it.fence == model.presentationAuthorityFence() && communicationOwner != null
                            }, model, { accountOpen = true }) {
                                if (communicationOwner == null) ChatList(state, model, openChat)
                                else ChatInbox(model, communicationOwner, chatInbox, model::openChatFromInbox,
                                    openChat, state.selectedChat?.locator(state.resolvedAccountId),
                                    detailSelected = state.selectedChat != null || secureSelection != null || roomSelection != null,
                                    onActivity = { model.navigate(Destination.Activity) },
                                    selectedEncrypted = secureSelection?.conversationId,
                                    selectedRoom = roomSelection?.room?.locator,
                                    folderState = folder, searchField = field, search = search, searchScope = searchScope,
                                    pageSelection = selection, pageState = page)
                            }
                        }
                        Destination.Activity -> ActivitySurface(state, model)
                        Destination.Calls -> if (communicationOwner != null) key(communicationSelections[Destination.Calls] ?: 0, phoneJourney) {
                            PhoneJourney(model, communicationOwner, phoneJourney, phoneNumber, { phoneNumber = it },
                                openKeypad, managedCalling, callingIdentity == CallingAccess.Sponsored, model::backToMessages)
                        }
                        Destination.Contacts -> ContactsSurface(state, model, onNumber = { number ->
                            if (hasPhone) {
                                phoneNumber = number
                                openKeypad = true
                                reenterCommunication(Destination.Calls)
                                model.navigate(Destination.Calls)
                            }
                        }, offerPhoneSelection = hasPhone)
                    }
                }
            }
        }
    }
    if (accountOpen) key(sessionEpoch) {
        AccountDialog(state, model, openApps = { accountOpen = false; appsOpen = true },
            openManagement = { accountOpen = false; managementOpen = true }) { accountOpen = false }
    }
    if (appsOpen && state.signedIn) key(sessionEpoch) {
        AppsScreen(model, close = { appsOpen = false })
    }
    if (managementOpen && state.signedIn) key(sessionEpoch) {
        CommunityManagementScreen(model, openApps = { managementOpen = false; appsOpen = true }, close = { managementOpen = false })
    }
    if (canParticipate) key(news) {
        ContentComposerDialog(state, model, contentComposerOpen, photoLaunch,
            channelName = news.feeds[news.current]?.page?.channel?.name ?: state.account?.name.orEmpty(),
            close = { contentComposerOpen = false },
            published = { contentComposerOpen = false; newsRefresh++ },
        )
    }
    if (newsDetails) ChannelDetailsDialog(news, state, model, close = { newsDetails = false }, onChanged = { newsRefresh++ })
    if (findChannels) FindNewsChannels(state, model) { findChannels = false }
    if (connectWebsite && !BuildConfig.PUBLIC_FREE_RELEASE) ConnectNewsWebsite(news, close = { connectWebsite = false }, added = { newsRefresh++ })
    if (chatOpen) ChatDialog(
        search = participantSearch,
        model = model,
        onEmail = { recipient ->
            emailRecipient = recipient
            selectTab(Destination.Email)
        },
    ) { chatOpen = false }
    val memberId = state.memberId
    if (memberId != null) ForegroundPhoneCallDialog(model, sessionEpoch)
    val callAccountId = state.resolvedAccountId
    if (memberId != null && callAccountId != null) callLaunch?.let { launch ->
        CallDialog(launch, memberId, callAccountId, model, model::dismissCall)
    }
    FounderActivationDialog(state, model)
    recoveryLink?.let { RecoveryLinkDialog(it, state, model) { recoveryLink = null } }
}

private fun screenTitle(state: AppState): String = when (state.destination) {
    Destination.Basstok -> localized("News")
    Destination.Email -> localized("Email")
    Destination.Home -> state.selectedContent?.let { contentHeading(it.title, it.body) } ?: localized("Stories")
    Destination.Messages -> state.selectedChat?.displayTitle(state.memberId) ?: localized("Messages")
    Destination.Activity -> localized("Activity")
    Destination.Search -> localized("Search")
    Destination.Calls -> localized("Phone")
    Destination.Contacts -> localized("Contacts")
    Destination.Communities -> localized("Communities")
    Destination.You -> localized("Account")
}

@Composable
internal fun HomeSurface(
    state: AppState,
    model: BasstokViewModel,
    onContent: () -> Unit,
    onAccount: () -> Unit,
) {
    if (state.account == null) {
        EmptyState(
            localized("Community unavailable"),
            localized("Your access changed or this community is no longer available."),
        )
        return
    }
    NativeListDetail(state.selectedContent != null, list = { ContentFeed(state, model, onContent) }) {
        if (state.selectedContent != null) ContentDetail(state, model, onAccount)
        else WelcomePane(localized("Choose Content"), localized("Read and join community discussions without losing your place."))
    }
}

@Composable
private fun ContentFeed(state: AppState, model: BasstokViewModel, onContent: () -> Unit) {
    val uriHandler = LocalUriHandler.current
    LazyColumn(contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp), modifier = Modifier.testTag("content-feed")) {
        item {
            Text(localized("What’s happening"), style = MaterialTheme.typography.headlineMedium, modifier = Modifier.semantics { heading() })
            Text(localized("Fresh from your community"), color = MaterialTheme.colorScheme.onSurfaceVariant)
            Row(
                Modifier.padding(vertical = 12.dp).horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                FilterChip(state.selectedLabelId == null, { model.refreshHome() }, { Text(localized("All")) })
                state.labels.take(4).forEach { label ->
                    FilterChip(state.selectedLabelId == label.id, { model.refreshHome(label.id) }, { Text(label.name, maxLines = 1) }, leadingIcon = { TopicDot(label.id) })
                }
            }
        }
        if (state.contents.isEmpty()) item {
            if (state.signedIn && state.selectedLabelId == null) {
                EmptyState(localized("Make your first connection"),
                    localized("Bring your email into Basstok, send a message, or explore phone and fax."),
                    localized("Open Messages"), { model.navigate(Destination.Messages) })
                TextButton(onClick = { uriHandler.openUri("https://github.com/basstok/phone") }) { Text(localized("Phone & fax guide")) }
                TextButton(onClick = onContent) { Text(localized("New Content")) }
            } else EmptyState(localized("Nothing here yet"), localized("Start the first useful discussion."), localized("New Content"), onContent)
        }
        items(state.contents, key = ContentSummary::id) { content -> ContentRow(content, state.labels, model) { model.openContent(content.id) } }
        if (state.contentNextOffset != null) item {
            TextButton(onClick = model::loadMoreContents, modifier = Modifier.fillMaxWidth()) { Text(localized("More Content")) }
        }
    }
}

@Composable
internal fun ContentRow(content: ContentSummary, labels: List<com.basstok.app.model.Label>, model: BasstokViewModel, testTag: String = "content-${content.id}", onClick: () -> Unit) {
    Column(Modifier.fillMaxWidth().testTag(testTag).clickable(onClick = onClick).padding(vertical = 16.dp, horizontal = 4.dp)) {
        MemberByline(content.authorLabel, content.author.memberId, relative(content.createdAt), model,
            attribution = content.attribution)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            modifier = Modifier.padding(top = 4.dp),
        ) {
            Text(contentHeading(content.title, content.excerpt), style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
            if (SystemLabel.Featured in content.systemLabels)
                Icon(painterResource(R.drawable.ms_star_filled), contentDescription = localized("Featured"))
        }
        if (content.title.isNotEmpty()) Text(content.excerpt, maxLines = 3, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 6.dp))
        FlowRow(Modifier.fillMaxWidth().padding(top = 8.dp), horizontalArrangement = Arrangement.SpaceBetween) {
            Text(localized("Views: {0}", content.views) + if (SystemLabel.RepliesPaused in content.systemLabels) " · " + localized("Replies paused") else "",
                style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.align(Alignment.CenterVertically).padding(end = 8.dp))
            labels.filter { label -> content.labels.any { it.id == label.id } }.forEach { label ->
                SuggestionChip(onClick = { model.refreshHome(label.id) }, label = { Text(label.name) }, icon = { TopicDot(label.id) })
            }
        }
        HorizontalDivider(Modifier.padding(top = 16.dp))
    }
}

@Composable
internal fun MemberByline(
    name: String, memberId: String?, time: String, model: BasstokViewModel,
    modifier: Modifier = Modifier, attribution: String? = null,
) {
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        MemberProfileButton(name, memberId, model)
        Column(Modifier.weight(1f)) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(name, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold)
                attribution?.let { Text(localized("via {0}", it), style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.align(Alignment.CenterVertically)) }
            }
            Text(time, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
internal fun ContentDetail(
    state: AppState, model: BasstokViewModel, onAccount: () -> Unit,
    news: NewsPresentation? = null,
) {
    val content = state.selectedContent ?: return
    val replyAvailability = state.contentReplyAvailability()
    val canModerate = state.contentCapabilities?.canModerate == true
    val custody = model.custodyScope()?.takeIf { news == null || news.current == NewsSource.Current(it.owner.accountId) }
    var custodialSelection by remember(custody, content.id) { mutableStateOf<Pair<String, String?>?>(null) }
    val selectedCopy = custodialSelection
    if (custody != null && selectedCopy != null &&
        (selectedCopy.second == null || state.comments.any { it.id == selectedCopy.second })) {
        key(custody, selectedCopy) {
            KeepContributionSheet(model, custody, selectedCopy.first, selectedCopy.second) { custodialSelection = null }
        }
    }
    var text by remember(content.id) { mutableStateOf("") }
    var parent by remember(content.id) { mutableStateOf<String?>(null) }
    var files by remember { mutableStateOf<List<android.net.Uri>>(emptyList()) }
    val attachmentScope = remember(content.id, state.memberId) {
        model.beginContentAttachmentScope(content.id)
    }
    DisposableEffect(attachmentScope) {
        onDispose {
            attachmentScope?.let(model::discardStagedAttachmentScope)
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) {
        attachmentScope?.let { scope ->
            model.stageAttachments(scope, it) { accepted -> files = accepted }
        }
    }
    val listState = rememberLazyListState()
    val replyScope = rememberCoroutineScope()
    val visibleComments = remember(state.comments) { state.comments.associateBy(Comment::id) }
    val threadedComments = remember(state.comments) { commentThread(state.comments) }
    LaunchedEffect(state.highlightedCommentId, threadedComments) {
        val index = threadedComments.indexOfFirst { it.comment.id == state.highlightedCommentId }
        if (index >= 0) listState.animateScrollToItem(index + 2)
    }
    LazyColumn(contentPadding = PaddingValues(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp), state = listState, modifier = Modifier.testTag("content-detail")) {
        item {
            NewsArticleHeading(news?.feeds?.get(news.current)?.page?.channel?.name ?: state.account?.name, content.title)
            Row(Modifier.fillMaxWidth().padding(top = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                MemberByline(content.authorLabel, content.author.memberId, relative(content.createdAt), model,
                    modifier = Modifier.weight(1f), attribution = content.attribution)
                if (SystemLabel.Featured in content.systemLabels)
                    Icon(
                        painterResource(R.drawable.ms_star_filled),
                        contentDescription = localized("Featured"),
                        modifier = Modifier.padding(end = 8.dp),
                    )
                if (state.signedIn) ContentActionsMenu(
                    content = content,
                    canModerate = canModerate,
                    model = model,
                    onBlock = content.author.memberId
                        ?.takeIf { it != state.memberId }
                        ?.let { id -> { model.blockMember(id) } },
                    onKeepCopy = if (custody != null && custody.owner.memberId == content.author.memberId)
                        ({ custodialSelection = content.id to null }) else null,
                )
            }
        }
        item {
            if (news != null) {
                val layout = remember(content.body, content.assetIds) { newsRootImageLayout(content.body, content.assetIds) }
                val gallery = newsRootPhotoGallery(layout, content.assetIds, state.assets)
                if (gallery.isEmpty()) AssetList(layout.attachments, state, model, news)
                layout.blocks.forEach { block ->
                    when (block) {
                        is NewsBodyBlock.Prose -> NewsMarkdown(block.text, state.serverUrl, Modifier.padding(vertical = 10.dp))
                        is NewsBodyBlock.Image -> key(block.id) {
                            AssetList(listOf(block.id), state, model, news, imageDescription = block.alt)
                        }
                    }
                }
                if (gallery.isNotEmpty()) NewsPhotoGallery(news, news.current, news.current.accountId, gallery)
            } else {
                AssetList(content.assetIds, state, model)
                if (content.body.isNotBlank()) Text(content.body, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.padding(top = 12.dp))
            }
            news?.client(news.current)?.let { client ->
                key(content.id) { NewsInlineMedia(client, content.mediaLinks, content.assetIds) }
            }
            if (SystemLabel.RepliesPaused in content.systemLabels)
                Text(
                    localized("Replies are paused"),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(top = 8.dp),
                )
            if (canModerate && SystemLabel.NeedsReview in content.systemLabels)
                Text(
                    localized("Awaiting review"),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.tertiary,
                )
            if (canModerate && SystemLabel.Hidden in content.systemLabels)
                Text(
                    localized("Hidden"),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.error,
                )
            Text(newsText(R.string.news_replies), style = MaterialTheme.typography.headlineSmall,
                modifier = Modifier.padding(top = 20.dp).semantics { heading() })
        }
        if (state.comments.isEmpty() && state.commentNextOffset == null) item { NewsListMessage(R.string.news_no_replies) }
        items(threadedComments, key = { it.comment.id }) { item ->
            val comment = item.comment
            val replyTo = comment.parentId?.let(visibleComments::get)
            val indent = (minOf(item.depth, 3) * 16).dp
            val replyLine = MaterialTheme.colorScheme.outlineVariant
            Column(Modifier.fillMaxWidth().padding(start = indent, top = 8.dp, bottom = 8.dp)
                .drawBehind {
                    if (item.depth > 0) drawLine(replyLine,
                        Offset(-8.dp.toPx(), 0f), Offset(-8.dp.toPx(), size.height), 2.dp.toPx())
                }) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    MemberByline(comment.authorLabel, comment.author.memberId, relative(comment.createdAt), model,
                        modifier = Modifier.weight(1f), attribution = comment.attribution)
                    if (state.signedIn && !comment.pending && !comment.failed)
                        CommentActionsMenu(
                            comment = comment,
                            canModerate = canModerate,
                            onPublish = { model.replaceCommentModeration(comment.id, null) },
                            onReview = { model.replaceCommentModeration(comment.id, SystemLabel.NeedsReview) },
                            onHide = { model.replaceCommentModeration(comment.id, SystemLabel.Hidden) },
                            onReport = { model.report(SafetySubjectKind.Comment, comment.id, content.id) },
                            onBlock = comment.author.memberId
                                ?.takeIf { it != state.memberId }
                                ?.let { id -> { model.blockMember(id) } },
                            onKeepCopy = if (custody != null && custody.owner.memberId == comment.author.memberId)
                                ({ custodialSelection = content.id to comment.id }) else null,
                        )
                }
                if (item.needsParentContext) Text(
                    replyTo?.let { localized("Replying to {0}", it.authorLabel) } ?: localized("Reply to an earlier comment"),
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(top = 6.dp),
                )
                CommentBody(comment, canModerate)
                AssetList(comment.assetIds, state, model, news)
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (comment.failed) {
                        TextButton(onClick = {
                            if (state.signedIn)
                                model.retryPendingWrite(comment.id)
                            else
                                onAccount()
                        }) { Text(if (state.signedIn) localized("Retry") else localized("Sign in to retry")) }
                        TextButton(onClick = { model.discardPendingWrite(comment.id) }) { Text(localized("Discard")) }
                    }
                    else if (comment.pending)
                        TextButton(onClick = {}, enabled = false) {
                            Text(localized("Sending…"))
                        }
                    else if (replyAvailability != ContentReplyAvailability.Unavailable)
                        TextButton(
                            onClick = {
                                parent = comment.id
                                replyScope.launch {
                                    listState.animateScrollToItem((listState.layoutInfo.totalItemsCount - 1).coerceAtLeast(0))
                                }
                            },
                            modifier = Modifier.testTag("comment-reply-${comment.id}"),
                        ) { Text(localized("Reply")) }
                }
                HorizontalDivider()
            }
        }
        if (state.commentNextOffset != null) item {
            TextButton(onClick = model::loadMoreComments, modifier = Modifier.fillMaxWidth()) { Text(newsText(R.string.news_earlier_replies)) }
        }
        if (replyAvailability == ContentReplyAvailability.Available) item {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (parent != null) AssistChip(onClick = { parent = null }, label = { Text(localized("Replying to a comment · clear")) })
                OutlinedTextField(
                    text,
                    { text = it },
                    label = { Text(newsText(R.string.news_write_reply)) },
                    modifier = Modifier.fillMaxWidth().testTag("comment-composer"),
                    minLines = 2,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = { picker.launch(arrayOf("*/*")) }) { Icon(painterResource(R.drawable.ms_attach_file), null); Text(if (files.isEmpty()) localized("Attach") else localized("Attachments: {0}", files.size)) }
                    MediaCaptureButtons(
                        captured = { uri ->
                            val scope = attachmentScope
                            if (scope == null) {
                                model.discardUnstagedAttachment(uri)
                            } else {
                                model.stageAttachments(scope, files + uri) { accepted ->
                                    files = accepted
                                }
                            }
                        },
                        discarded = model::discardUnstagedAttachment,
                    )
                    Button(onClick = { if (text.isNotBlank() || files.isNotEmpty()) { model.reply(text, parent, attachmentScope); text = ""; parent = null; files = emptyList() } }, modifier = Modifier.testTag("news-send-reply")) { Text(localized("Reply")) }
                }
            }
        }
    }
}

@Composable
private fun ContentActionsMenu(
    content: Content,
    canModerate: Boolean,
    model: BasstokViewModel,
    onBlock: (() -> Unit)?,
    onKeepCopy: (() -> Unit)?,
) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }) {
            Icon(painterResource(R.drawable.ms_more_vert), localized("More actions"))
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            if (onKeepCopy != null) DropdownMenuItem(
                text = { Text(localized("Keep a personal copy")) },
                onClick = { open = false; onKeepCopy() },
            )
            if (canModerate) {
                if (SystemLabel.NeedsReview in content.systemLabels ||
                    SystemLabel.Hidden in content.systemLabels)
                    DropdownMenuItem(
                        text = { Text(localized("Publish")) },
                        leadingIcon = { Icon(painterResource(R.drawable.ms_check_circle), null) },
                        onClick = { open = false; model.replaceContentModeration(null) },
                    )
                if (SystemLabel.NeedsReview !in content.systemLabels)
                    DropdownMenuItem(
                        text = { Text(localized("Send for review")) },
                        leadingIcon = { Icon(painterResource(R.drawable.ms_pending_actions), null) },
                        onClick = {
                            open = false
                            model.replaceContentModeration(SystemLabel.NeedsReview)
                        },
                    )
                if (SystemLabel.Hidden !in content.systemLabels)
                    DropdownMenuItem(
                        text = { Text(localized("Hide"), color = MaterialTheme.colorScheme.error) },
                        leadingIcon = { Icon(painterResource(R.drawable.ms_visibility_off), null) },
                        onClick = {
                            open = false
                            model.replaceContentModeration(SystemLabel.Hidden)
                        },
                    )
                HorizontalDivider()
                listOf(
                    null to localized("Everyone"),
                    SystemLabel.MembersOnly to localized("Members"),
                    SystemLabel.SupportersOnly to localized("Supporters and team"),
                    SystemLabel.TeamOnly to localized("Team"),
                ).forEach { (audience, title) ->
                    val selected = when (audience) {
                        null -> content.systemLabels.none {
                            it == SystemLabel.MembersOnly ||
                                it == SystemLabel.SupportersOnly ||
                                it == SystemLabel.TeamOnly
                        }
                        else -> audience in content.systemLabels
                    }
                    DropdownMenuItem(
                        text = { Text(localized("Content access · {0}", title)) },
                        leadingIcon = {
                            if (selected) Icon(painterResource(R.drawable.ms_check), null)
                            else Icon(painterResource(R.drawable.ms_lock), null)
                        },
                        onClick = {
                            open = false
                            model.replaceContentAudience(audience)
                        },
                    )
                }
                DropdownMenuItem(
                    text = {
                        Text(
                            if (SystemLabel.RepliesPaused in content.systemLabels)
                                localized("Resume replies") else localized("Pause replies"),
                        )
                    },
                    leadingIcon = { Icon(painterResource(R.drawable.ms_pause_circle_filled), null) },
                    onClick = {
                        open = false
                        model.setContentRepliesPaused(
                            SystemLabel.RepliesPaused !in content.systemLabels,
                        )
                    },
                )
                DropdownMenuItem(
                    text = {
                        Text(
                            if (SystemLabel.Featured in content.systemLabels)
                                localized("Remove from featured") else localized("Feature"),
                        )
                    },
                    leadingIcon = { Icon(painterResource(R.drawable.ms_star_filled), null) },
                    onClick = {
                        open = false
                        model.setContentFeatured(
                            SystemLabel.Featured !in content.systemLabels,
                        )
                    },
                )
                HorizontalDivider()
            }
            DropdownMenuItem(
                text = { Text(localized("Report Content")) },
                leadingIcon = { Icon(painterResource(R.drawable.ms_report), null) },
                onClick = { open = false; model.report(SafetySubjectKind.Content, content.id) },
            )
            if (onBlock != null) DropdownMenuItem(
                text = { Text(localized("Block Member")) },
                leadingIcon = { Icon(painterResource(R.drawable.ms_block), null) },
                onClick = { open = false; onBlock() },
            )
        }
    }
}

@Composable
private fun CommentActionsMenu(
    comment: Comment,
    canModerate: Boolean,
    onPublish: () -> Unit,
    onReview: () -> Unit,
    onHide: () -> Unit,
    onReport: () -> Unit,
    onBlock: (() -> Unit)?,
    onKeepCopy: (() -> Unit)?,
) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }) {
            Icon(painterResource(R.drawable.ms_more_vert), localized("Comment actions"))
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            if (onKeepCopy != null) DropdownMenuItem(
                text = { Text(localized("Keep a personal copy")) },
                onClick = { open = false; onKeepCopy() },
            )
            if (canModerate) {
                if (SystemLabel.NeedsReview in comment.systemLabels ||
                    SystemLabel.Hidden in comment.systemLabels)
                    DropdownMenuItem(
                        text = { Text(localized("Publish")) },
                        leadingIcon = { Icon(painterResource(R.drawable.ms_check_circle), null) },
                        onClick = { open = false; onPublish() },
                    )
                if (SystemLabel.NeedsReview !in comment.systemLabels)
                    DropdownMenuItem(
                        text = { Text(localized("Send for review")) },
                        leadingIcon = { Icon(painterResource(R.drawable.ms_pending_actions), null) },
                        onClick = { open = false; onReview() },
                    )
                if (SystemLabel.Hidden !in comment.systemLabels)
                    DropdownMenuItem(
                        text = { Text(localized("Hide"), color = MaterialTheme.colorScheme.error) },
                        leadingIcon = { Icon(painterResource(R.drawable.ms_visibility_off), null) },
                        onClick = { open = false; onHide() },
                    )
                HorizontalDivider()
            }
            DropdownMenuItem(
                text = { Text(localized("Report comment")) },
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

@Composable
private fun MessagesSurface(
    state: AppState,
    secureSelection: XmppChatSelection?,
    roomSelection: XmppRoomSelection?,
    model: BasstokViewModel,
    onAccount: () -> Unit,
    inbox: @Composable () -> Unit,
) {
    NativeListDetail(secureSelection != null || roomSelection != null || state.selectedChat != null, list = inbox) { showBack ->
        val back = if (showBack) ({ model.back(); Unit }) else null
        if (roomSelection != null) SecureRoomDetail(roomSelection, back)
        else if (secureSelection != null) SecureMessageDetail(secureSelection, back)
        else if (state.selectedChat != null) ChatDetail(state, model, onAccount, back)
        else WelcomePane(localized("Choose a chat"), localized("Messages stay private to their participants."))
    }
}

@Composable
internal fun ChatList(state: AppState, model: BasstokViewModel, onChat: () -> Unit) {
    LazyColumn(contentPadding = PaddingValues(16.dp)) {
        if (state.chats.isEmpty()) item {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                EmptyState(localized("No messages yet"), localized("Choose a person, email address or phone number to start."))
                Button(onClick = onChat, enabled = state.signedIn && !state.busy,
                    modifier = Modifier.testTag("empty-new-message")) { Text(localized("New message")) }
            }
        }
        items(state.chats, key = Chat::id) { chat -> ListItem(
            headlineContent = { Text(chat.displayTitle(state.memberId), fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            supportingContent = { Column {
                Text(chat.latestMessage?.fax?.let { localized("Fax") }
                    ?: chat.latestMessage?.sip?.let { localized("External account text") + ": " + it.text }
                    ?: chat.latestMessage?.sms?.text ?: chat.latestMessage?.body ?: localized("No messages yet"), maxLines = 1, overflow = TextOverflow.Ellipsis)
                (chat.latestMessage?.attribution ?: chat.attribution)?.let {
                    Text(localized("via {0}", it), style = MaterialTheme.typography.labelSmall)
                }
            } },
            trailingContent = { Text(relative(chat.latestMessage?.createdAt ?: chat.createdAt), style = MaterialTheme.typography.labelSmall) },
            modifier = Modifier.clickable { model.openChat(chat.id) }.testTag("chat-${chat.id}"),
        ) }
        if (state.chatNextOffset != null) item {
            TextButton(onClick = model::loadMoreChats, modifier = Modifier.fillMaxWidth()) { Text(localized("More chats")) }
        }
    }
}

@Composable
private fun ChatActions(chat: Chat, state: AppState, model: BasstokViewModel) {
    val phoneFence = model.presentationAuthorityFence()
    var showsActions by remember(chat.id, phoneFence) { mutableStateOf(false) }
    var showsTexts by remember(chat.id, phoneFence) { mutableStateOf(false) }
    var showsCalling by remember(chat.id, phoneFence) { mutableStateOf(false) }
    if (showsCalling && state.signedIn && state.selectedChat?.id == chat.id) {
        key(chat.id, phoneFence) { ChatCallingSheet(chat.id, model) { showsCalling = false } }
    }
    if (showsTexts && state.signedIn && state.selectedChat?.id == chat.id) {
        key(chat.id, phoneFence) { ChatPhoneSheet(chat.id, model) { showsTexts = false } }
    }
    // Direct controls retain the
    // current account and Connection gates, independent of header placement.
    if (state.signedIn &&
        chat.canStartCall(state.memberId, state.memberConnections)) {
        IconButton(onClick = {
            model.presentCall(AndroidCallLaunch.Start(chat.id, CallMedia.Audio))
        }, modifier = Modifier.testTag("chat-audio-call")) {
            Icon(painterResource(R.drawable.ms_call), localized("Start audio call"))
        }
        IconButton(onClick = {
            model.presentCall(AndroidCallLaunch.Start(chat.id, CallMedia.Video))
        }, modifier = Modifier.testTag("chat-video-call")) {
            Icon(painterResource(R.drawable.ms_videocam), localized("Start video call"))
        }
    }
    Box {
        IconButton(onClick = { showsActions = true }, modifier = Modifier.testTag("chat-actions")) {
            Icon(painterResource(R.drawable.ms_more_vert), localized("More actions"))
        }
        DropdownMenu(expanded = showsActions, onDismissRequest = { showsActions = false }) {
            if (state.signedIn && !chat.importedHistory && !chat.hasForeignMembers()) {
                DropdownMenuItem(text = { Text(localized("Phone settings")) },
                    leadingIcon = { Icon(painterResource(R.drawable.ms_call), null) },
                    onClick = { showsActions = false; showsCalling = true })
                DropdownMenuItem(text = { Text(localized("Text messages")) },
                    leadingIcon = { Icon(painterResource(R.drawable.ms_sms), null) },
                    onClick = { showsActions = false; showsTexts = true })
            }
            if (state.signedIn && chat.canSendTextAs(model.communicationOwner()))
                DropdownMenuItem(text = { Text(localized("Report chat")) },
                leadingIcon = { Icon(painterResource(R.drawable.ms_report), null) },
                onClick = {
                    showsActions = false
                    model.report(SafetySubjectKind.Chat, chat.id,
                        chatOwnerAccountId = chat.ownerAccountId?.takeIf { chat.hasForeignMembers() })
                })
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChatDetail(state: AppState, model: BasstokViewModel, onAccount: () -> Unit, back: (() -> Unit)? = null) {
    val chat = state.selectedChat ?: return
    val currentMember = model.communicationOwner()
    val locationFence = model.presentationAuthorityFence()
    val formerGroup = chat.isFormerPersonalGroupFor(currentMember, model.encryptedGroupsSelected(currentMember))
    val localWrite = chat.ownerAccountId == currentMember?.accountId && !chat.hasForeignMembers() && !chat.importedHistory && !formerGroup
    val canCompose = chat.canComposeRestTextAs(currentMember) && !formerGroup
    val target = chat.locator(currentMember?.accountId)
    var text by remember(target, currentMember) { mutableStateOf("") }
    var files by remember(target, currentMember) { mutableStateOf<List<android.net.Uri>>(emptyList()) }
    val attachmentScope = remember(target, currentMember, localWrite) {
        if (localWrite) model.beginChatAttachmentScope(chat.id) else null
    }
    DisposableEffect(attachmentScope) {
        onDispose {
            attachmentScope?.let(model::discardStagedAttachmentScope)
        }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) {
        attachmentScope?.let { scope ->
            model.stageAttachments(scope, it) { accepted -> files = accepted }
        }
    }
    val messageListState = rememberLazyListState(
        initialFirstVisibleItemIndex = (state.messages.size - 1).coerceAtLeast(0),
    )
    LaunchedEffect(state.highlightedMessageId, state.messages) {
        val index = state.messages.indexOfFirst { it.id == state.highlightedMessageId }
        if (index >= 0) messageListState.animateScrollToItem(index)
    }
    Column(Modifier.fillMaxSize()) {
        val peer = chat.participants.singleOrNull { it.identity != currentMember && it.accountId == currentMember?.accountId }
            ?.takeIf { chat.participants.size == 2 }
        TopAppBar(
            title = {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    val title = if (chat.importedHistory) chat.title?.takeIf(String::isNotBlank)
                        ?: localized("Imported history") else chat.displayTitleFor(currentMember)
                    MemberAvatar(title, peer?.id, model, 40.dp)
                    Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f).testTag("chat-title"))
                }
            },
            subtitle = {
                if (chat.importedHistory) Text(localized("Imported history · Read-only"))
                else if (peer == null) Text(chat.participants.joinToString { it.displayName },
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            },
            navigationIcon = {
                back?.let { IconButton(onClick = it) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) } }
            },
            actions = { if (!chat.importedHistory) ChatActions(chat, state, model) },
            windowInsets = WindowInsets(0, 0, 0, 0),
        )
        if (localWrite) DirectConnectionControls(chat, state, model, onAccount)
        if (chat.assetIds.isNotEmpty()) {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) { AssetList(chat.assetIds, state, model) }
        }
        HorizontalDivider()
        LazyColumn(Modifier.weight(1f).testTag("chat-messages"), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp), state = messageListState) {
            if (state.messageNextOffset != null) item {
                TextButton(onClick = model::loadMoreMessages, modifier = Modifier.fillMaxWidth()) { Text(localized("Earlier messages")) }
            }
            items(state.messages, key = Message::id) { message ->
                val isCurrentMember = message.memberId != null && message.memberId == state.memberId &&
                    (message.authorAccountId == null || message.authorAccountId == currentMember?.accountId)
                Row(Modifier.fillMaxWidth(), horizontalArrangement = if (isCurrentMember) Arrangement.End else Arrangement.Start) {
                Surface(color = if (isCurrentMember) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.secondaryContainer, contentColor = if (isCurrentMember) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSecondaryContainer, shape = MaterialTheme.shapes.large, modifier = Modifier.widthIn(max = 520.dp).testTag("message-${message.id}")) {
                    Column(Modifier.padding(horizontal = 14.dp, vertical = 9.dp)) {
                        message.fax?.let { fax ->
                            Text(localized(if (fax.direction == "incoming") "External fax" else "Fax"), style = MaterialTheme.typography.labelMedium)
                            Text(if (fax.direction == "incoming") fax.from else localized("To: {0}", fax.to), style = MaterialTheme.typography.labelSmall)
                            Text(localized("Pages: {0}", fax.pages.toString()), style = MaterialTheme.typography.labelSmall)
                            Text(localized(when (fax.status) {
                                "received" -> "Received"
                                "delivered" -> "Delivered"
                                "failed" -> "Delivery failed"
                                else -> "Delivery unconfirmed. Check with the recipient before sending another fax."
                            }), style = MaterialTheme.typography.labelSmall)
                        }
                        message.sms?.let { sms ->
                            Text(localized(if (sms.direction == "incoming") "External text message" else "Text message"), style = MaterialTheme.typography.labelMedium)
                            Text(if (sms.direction == "incoming") sms.from else localized("To: {0}", sms.to), style = MaterialTheme.typography.labelSmall)
                            if (sms.direction == "outgoing") {
                                chat.participants.firstOrNull { it.id == message.memberId }?.let {
                                    Text(it.displayName, style = MaterialTheme.typography.labelSmall)
                                }
                            }
                            Text(smsStatusText(sms.status), style = MaterialTheme.typography.labelSmall)
                        }
                        message.sip?.let { sip ->
                            Text(localized("External account text"), style = MaterialTheme.typography.labelMedium)
                            Text(if (sip.direction == "incoming") sip.from else localized("To: {0}", sip.to), style = MaterialTheme.typography.labelSmall)
                            if (sip.direction == "outgoing") chat.participants.firstOrNull { it.id == message.memberId }?.let {
                                Text(it.displayName, style = MaterialTheme.typography.labelSmall)
                            }
                            Text(sipStatusText(sip.status), style = MaterialTheme.typography.labelSmall)
                        }
                        message.email?.let { email ->
                            Text(localized("External email"), style = MaterialTheme.typography.labelMedium)
                            Text(email.claimedFrom, style = MaterialTheme.typography.labelSmall)
                            if (email.subject.isNotEmpty())
                                Text(email.subject, style = MaterialTheme.typography.titleSmall)
                        }
                        val messageText = message.sip?.text ?: message.sms?.text ?: message.outgoingEmail?.text ?: message.body
                        message.outgoingEmail?.let { email ->
                            Text(localized("Email to {0}", email.to), style = MaterialTheme.typography.labelMedium)
                            if (email.subject.isNotEmpty()) Text(email.subject, style = MaterialTheme.typography.titleSmall)
                            Text(emailStatusText(email.status), style = MaterialTheme.typography.labelSmall)
                        }
                        message.historicalAuthor?.let { Text(it, style = MaterialTheme.typography.labelMedium) }
                        if (messageText.isNotEmpty()) Text(messageText)
                        message.location?.let { location ->
                            ReceivedMessageLocation(location) {
                                val current = model.state.value
                                currentMember != null && model.communicationOwner() == currentMember &&
                                    locationFence == model.presentationAuthorityFence() &&
                                    current.selectedChat?.locator(currentMember.accountId) == target &&
                                    current.messages.any { it.id == message.id && it.location == location }
                            }
                        }
                        if (localWrite) AssetList(message.assetIds, state, model)
                        else if (chat.importedHistory && currentMember != null)
                            ImportedMessageAttachments(model, currentMember, chat, message)
                        message.attribution?.let { Text(localized("via {0}", it), style = MaterialTheme.typography.labelSmall) }
                        Text(if (message.pending) localized("Sending…") else if (message.failed && message.sip == null) localized("Not sent") else relative(message.createdAt), style = MaterialTheme.typography.labelSmall)
                        if (message.failed) Row {
                            if (canCompose || message.sip != null) TextButton(onClick = {
                                model.retryPendingWrite(message.id)
                            }) { Text(localized("Retry")) }
                            TextButton(onClick = { model.discardPendingWrite(message.id) }) { Text(localized("Discard")) }
                        }
                        else if (canCompose && !isCurrentMember && !message.pending)
                            SafetyActionsMenu(
                                localized("Report message"),
                                { model.report(SafetySubjectKind.Message, message.id, chat.id,
                                    chat.ownerAccountId?.takeIf { chat.hasForeignMembers() }) },
                                message.memberId?.let { memberId ->
                                    (message.authorAccountId ?: chat.ownerAccountId?.takeUnless { chat.hasForeignMembers() })
                                        ?.let { accountId -> { model.blockMember(MemberIdentity(accountId, memberId)) } }
                                },
                            )
                    }
                }
            } }
        }
        if (state.someoneTypingInSelectedChat) ChatTypingStatus()
        HorizontalDivider()
        if (chat.isFormerPersonalDirectFor(currentMember)) Text(
            stringResource(R.string.secure_chat_former_history), Modifier.padding(12.dp),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (formerGroup) Text(
            localized("To send an encrypted message, start from New message."), Modifier.padding(12.dp),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (canCompose && target != null && currentMember != null)
            Row(Modifier.fillMaxWidth().padding(8.dp), verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                if (attachmentScope != null) {
                    IconButton(onClick = { picker.launch(arrayOf("*/*")) }) {
                        Icon(painterResource(R.drawable.ms_attach_file), if (files.isEmpty()) localized("Attach") else localized("{0} files attached", files.size))
                    }
                    MediaCaptureButtons(
                        captured = { uri ->
                            model.stageAttachments(attachmentScope, files + uri) { accepted -> files = accepted }
                        },
                        discarded = model::discardUnstagedAttachment,
                    )
                }
                OutlinedTextField(text, {
                    text = it
                    model.chatComposerChanged(target, currentMember, it)
                }, placeholder = { Text(localized("Message…")) }, modifier = Modifier.weight(1f).testTag("chat-compose-text"), maxLines = 5)
                FilledIconButton(onClick = {
                    if (model.sendMessage(target, currentMember, text, attachmentScope)) {
                        text = ""
                        model.chatComposerChanged(target, currentMember, text)
                        files = emptyList()
                    }
                }, shapes = IconButtonDefaults.shapes(), enabled = text.isNotBlank(), modifier = Modifier.testTag("chat-send-text")) {
                    Icon(painterResource(R.drawable.ms_send), localized("Send"))
                }
            }
    }
}

@Composable
internal fun ChatTypingStatus() {
    Text(
        localized("Someone is typing…"),
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 20.dp, vertical = 6.dp)
            .testTag("chat-typing-status")
            .semantics { liveRegion = LiveRegionMode.Polite },
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        style = MaterialTheme.typography.labelMedium,
    )
}

@Composable
private fun DirectConnectionControls(
    chat: Chat,
    state: AppState,
    model: BasstokViewModel,
    onAccount: () -> Unit,
) {
    val currentMemberId = state.memberId ?: return
    val otherMemberId = chat.directOtherMemberId(currentMemberId) ?: return
    val otherName = chat.participants.firstOrNull { it.id == otherMemberId }
        ?.displayName ?: "this member"
    val connection = state.memberConnections.between(currentMemberId, otherMemberId)
    val updating = state.connectionMutationMemberId == otherMemberId
    val canMutate = state.signedIn
    var connectionMenu by remember(otherMemberId) { mutableStateOf(false) }
    var confirmsRemoval by remember(otherMemberId) { mutableStateOf(false) }

    if (confirmsRemoval) AlertDialog(
        onDismissRequest = { confirmsRemoval = false },
        title = { Text(localized("Remove connection with {0}?", otherName)) },
        text = { Text(localized("Your messages stay. Connect again to make calls.")) },
        confirmButton = { TextButton(onClick = {
            confirmsRemoval = false
            model.removeMemberConnection(otherMemberId)
        }) { Text(localized("Remove connection")) } },
        dismissButton = { TextButton(onClick = { confirmsRemoval = false }) { Text(localized("Keep connection")) } },
    )

    Card(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp)
        .testTag("connection-$otherMemberId")) {
        Column(Modifier.padding(horizontal = 14.dp, vertical = 10.dp)) {
            when {
                connection?.status == MemberConnectionStatus.Accepted -> {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(localized("Connected with {0}", otherName), fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                        Box {
                            IconButton(enabled = !updating, onClick = { connectionMenu = true }) {
                                Icon(painterResource(R.drawable.ms_more_vert), localized("Connection options"))
                            }
                            DropdownMenu(expanded = connectionMenu, onDismissRequest = { connectionMenu = false }) {
                                DropdownMenuItem(text = { Text(localized("Remove connection")) }, onClick = {
                                    connectionMenu = false
                                    confirmsRemoval = true
                                })
                            }
                        }
                    }
                }
                connection?.isIncomingFor(currentMemberId) == true -> {
                    Text(localized("{0} wants to connect", otherName), fontWeight = FontWeight.SemiBold)
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween) {
                        Button(
                            enabled = !updating,
                            onClick = {
                                if (canMutate) model.acceptMemberConnection(otherMemberId)
                                else onAccount()
                            },
                        ) { Text(if (updating) "Accepting…" else localized("Accept")) }
                        Box {
                            IconButton(enabled = !updating, onClick = { connectionMenu = true }) {
                                Icon(painterResource(R.drawable.ms_more_vert), localized("Connection options"))
                            }
                            DropdownMenu(expanded = connectionMenu, onDismissRequest = { connectionMenu = false }) {
                                DropdownMenuItem(text = { Text(localized("Decline request")) }, onClick = {
                                    connectionMenu = false
                                    model.removeMemberConnection(otherMemberId)
                                })
                            }
                        }
                    }
                }
                connection?.status == MemberConnectionStatus.Pending -> {
                    Text(localized("Connection requested"), fontWeight = FontWeight.SemiBold)
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            localized("Waiting for {0} to accept.", otherName),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.weight(1f),
                        )
                        Box {
                            IconButton(enabled = !updating, onClick = { connectionMenu = true }) {
                                Icon(painterResource(R.drawable.ms_more_vert), localized("Connection options"))
                            }
                            DropdownMenu(expanded = connectionMenu, onDismissRequest = { connectionMenu = false }) {
                                DropdownMenuItem(text = { Text(localized("Withdraw request")) }, onClick = {
                                    connectionMenu = false
                                    model.removeMemberConnection(otherMemberId)
                                })
                            }
                        }
                    }
                }
                !state.memberConnectionsLoaded -> Text(
                    localized("Connection status unavailable · refresh to retry"),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                else -> Row(verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(localized("Connect with {0}", otherName), fontWeight = FontWeight.SemiBold)
                        Text(
                            localized("Connections enable calls."),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    Button(
                        enabled = !updating,
                        onClick = {
                            if (canMutate) model.requestMemberConnection(otherMemberId)
                            else onAccount()
                        },
                    ) { Text(if (updating) localized("Sending…") else localized("Connect")) }
                }
            }
        }
    }
}

@Composable
private fun ActivitySurface(state: AppState, model: BasstokViewModel) {
    LazyColumn(Modifier.fillMaxSize().widthIn(max = 760.dp), contentPadding = PaddingValues(16.dp)) {
        item { Text(localized("Activity"), style = MaterialTheme.typography.headlineMedium, modifier = Modifier.padding(bottom = 8.dp).semantics { heading() }) }
        if (state.notifications.isEmpty()) item { EmptyState(localized("You’re all caught up"), localized("Replies and new messages will appear here.")) }
        items(state.notifications, key = Notification::id) { item -> ListItem(
            leadingContent = { BadgedBox(badge = { if (!item.read) Badge() }) { Icon(if (item.chatId != null) painterResource(R.drawable.ms_chat_bubble) else painterResource(R.drawable.ms_forum), null) } },
            headlineContent = { Text(item.targetLabel, fontWeight = if (item.read) FontWeight.Normal else FontWeight.Bold) },
            supportingContent = { Text(item.preview, maxLines = 2, overflow = TextOverflow.Ellipsis) },
            trailingContent = { Text(relative(item.createdAt), style = MaterialTheme.typography.labelSmall) },
            modifier = Modifier.clickable { model.openNotification(item) },
        ) }
        if (state.notificationNextOffset != null) item {
            TextButton(onClick = model::loadMoreActivity, modifier = Modifier.fillMaxWidth()) { Text(localized("Older activity")) }
        }
    }
}

@Composable
internal fun SearchSurface(state: AppState, model: BasstokViewModel, back: () -> Unit) {
    val epoch by model.sessionEpoch.collectAsStateWithLifecycle()
    key(epoch, state.resolvedAccountId, state.memberId) {
        val field = rememberTextFieldState(initialText = state.searchQuery)
        val listState = rememberLazyListState()
        NativeSearch(field, "search-field", onSubmit = { model.search(it) }, navigateBack = back) { dismissSearch ->
            LazyColumn(Modifier.align(Alignment.CenterHorizontally).widthIn(max = 840.dp).fillMaxWidth(),
                state = listState, contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                items(state.searchResults, key = SearchHit::contentId) { hit ->
                    val excerpt = remember(hit.excerpt, state.serverUrl) { newsPreviewText(hit.excerpt, state.serverUrl) }
                    ListItem(headlineContent = { Text(contentHeading(hit.title, excerpt), fontWeight = FontWeight.Bold) },
                        supportingContent = { if (hit.title.isNotEmpty()) Text(excerpt, maxLines = 3, overflow = TextOverflow.Ellipsis) },
                        modifier = Modifier.testTag("search-result-${hit.contentId}")
                            .clickable { dismissSearch(); model.openContent(hit.contentId) })
                }
                if (state.searchNextOffset != null) item {
                    TextButton(onClick = model::loadMoreSearch, modifier = Modifier.fillMaxWidth()) { Text(localized("More results")) }
                }
            }
        }
    }
}

@Composable
private fun EmptyState(title: String, body: String, action: String? = null, onAction: (() -> Unit)? = null) { Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) { Text(title, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold); Text(body, color = MaterialTheme.colorScheme.onSurfaceVariant); if (action != null && onAction != null) Button(onClick = onAction) { Text(action) } } }
@Composable
private fun WelcomePane(title: String, body: String) = Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { EmptyState(title, body) }
internal fun relative(value: String?): String {
    if (value == null) return ""
    return runCatching {
        val locale = AppLocalization.presentationLocale
        val pattern = android.text.format.DateFormat.getBestDateTimePattern(locale, "MMMd")
        java.text.SimpleDateFormat(pattern, locale).format(java.util.Date.from(Instant.parse(value)))
    }.getOrDefault("")
}
