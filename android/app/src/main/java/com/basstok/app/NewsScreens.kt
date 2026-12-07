package com.basstok.app

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.text.DateFormat
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.PageSize
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.SaveableStateHolder
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.basstok.app.api.BasstokApi
import com.basstok.app.model.Asset
import com.basstok.app.model.Comment
import com.basstok.app.model.Reference
import com.basstok.app.model.Content
import com.basstok.app.model.MemberIdentity
import com.basstok.app.model.Page
import com.basstok.app.model.PhotoCredit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.Date

internal sealed interface NewsScreen {
    data object Today : NewsScreen
    data object Following : NewsScreen
    data class Channel(val source: NewsSource) : NewsScreen
    data class Website(val link: XenForoLink, val target: XenForoTarget, val from: NewsScreen) : NewsScreen
    data class Story(val source: NewsSource, val accountId: String, val id: String, val from: NewsScreen) : NewsScreen
}

internal fun defaultNewsScreen(confirmedEmpty: Boolean): NewsScreen =
    if (confirmedEmpty) NewsScreen.Following else NewsScreen.Today

// Resolve only the existing official
// public source; the expected Story is an exact ID, not a title or first row.
internal const val OfficialWelcomeStoryId = "d1ee7e1b-7e6e-406b-974d-038adfa5243f"
internal fun initialOfficialWelcome(feed: NewsFeed?): NewsScreen.Story? =
    feed?.takeUnless { it.failed }?.page?.let { page ->
        NewsScreen.Story(NewsSource.Official, page.channel.accountId,
            OfficialWelcomeStoryId, NewsScreen.Channel(NewsSource.Official))
    }

private data class NewsPictureKey(val source: NewsSource, val accountId: String, val id: String, val type: String)

internal class NewsPictures {
    private val images = object : LruCache<NewsPictureKey, Bitmap>(16 * 1024 * 1024) {
        override fun sizeOf(key: NewsPictureKey, value: Bitmap) = value.allocationByteCount
    }
    private var revisions = mutableMapOf<NewsSource, Long>()

    fun get(source: NewsSource, accountId: String, media: NewsMedia): Bitmap? =
        images.get(NewsPictureKey(source, accountId, media.id, media.type))

    suspend fun read(source: NewsSource, accountId: String, media: NewsMedia, client: BasstokApi): Bitmap? {
        val key = NewsPictureKey(source, accountId, media.id, media.type)
        val revision = revisions[source] ?: 0
        try {
            val bytes = client.newsImage(media.id, media.type)
            val image = bytes?.let { withContext(Dispatchers.Default) { decodeNewsPicture(it) } }
            if ((revisions[source] ?: 0) != revision) return null
            if (image == null) images.remove(key) else images.put(key, image)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.newsAccessClosed()) images.remove(key)
        }
        return images.get(key)
    }

    fun retire(source: NewsSource) {
        revisions[source] = (revisions[source] ?: 0) + 1
        images.snapshot().keys.filter { it.source == source }.forEach(images::remove)
    }
}

private fun decodeNewsPicture(bytes: ByteArray): Bitmap? {
    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    if (options.outWidth <= 0 || options.outHeight <= 0) return null
    options.inSampleSize = 1
    while (maxOf(options.outWidth, options.outHeight) / options.inSampleSize > 1_200) {
        options.inSampleSize *= 2
    }
    options.inJustDecodeBounds = false
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
}

@Composable
internal fun NewsImage(
    presentation: NewsPresentation, source: NewsSource, accountId: String,
    media: NewsMedia, modifier: Modifier = Modifier, crop: Boolean = true, showPhotoCredit: Boolean = false,
    imageDescription: String? = null, expandOnTap: Boolean = false,
) {
    val client = presentation.client(source) ?: return
    val picture = remember(presentation, source, accountId, media.id, media.type) {
        mutableStateOf(presentation.pictures.get(source, accountId, media))
    }
    var settled by remember(picture) { mutableStateOf(false) }
    var expanded by remember(picture) { mutableStateOf(false) }
    LaunchedEffect(presentation, source, accountId, media.id, media.type) {
        picture.value = presentation.pictures.read(source, accountId, media, client)
        settled = true
    }
    val description = imageDescription?.takeIf(String::isNotBlank)
    val image = picture.value
    if (image == null) {
        if (expandOnTap) Box(modifier, contentAlignment = Alignment.Center) {
            if (settled) Text(localized("Image unavailable"), style = MaterialTheme.typography.bodySmall)
            else CircularProgressIndicator()
        }
        return
    }
    Image(image.asImageBitmap(), contentDescription = description,
        modifier = modifier.then(if (expandOnTap) Modifier.clickable { expanded = true } else Modifier).testTag("news-image-${media.id}"),
        contentScale = if (crop) ContentScale.Crop else ContentScale.Fit)
    if (showPhotoCredit) media.photoCredit?.let { credit -> NewsPhotoCredit(credit, media.id) }
    if (expandOnTap && expanded) Dialog(onDismissRequest = { expanded = false },
        properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize().padding(12.dp), shape = MaterialTheme.shapes.large) {
            Column(Modifier.fillMaxSize().padding(12.dp)) {
                Image(image.asImageBitmap(), description, Modifier.fillMaxWidth().weight(1f)
                    .testTag("news-expanded-photo-${media.id}"), contentScale = ContentScale.Fit)
                media.photoCredit?.let { NewsPhotoCredit(it, media.id) }
                TextButton({ expanded = false }, Modifier.align(Alignment.End)) { Text(localized("Done")) }
            }
        }
    }
}

@Composable
internal fun NewsPhotoGallery(news: NewsPresentation, source: NewsSource, accountId: String, assets: List<Asset>) {
    key(news, source, accountId, assets.map(Asset::id)) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val pageWidth = (maxWidth * .60f).coerceAtMost(260.dp)
            val imageHeight = (pageWidth * (16f / 9f)).coerceAtMost(420.dp)
            val pager = rememberPagerState { assets.size }
            HorizontalPager(
                state = pager, pageSize = PageSize.Fixed(pageWidth), pageSpacing = 12.dp,
                modifier = Modifier.fillMaxWidth().testTag("news-photo-gallery"),
                verticalAlignment = Alignment.Top, key = { assets[it].id },
            ) { index ->
                val asset = assets[index]
                Column(Modifier.fillMaxWidth().testTag("news-gallery-page-${asset.id}")) {
                    NewsImage(news, source, accountId, NewsMedia(asset.id, asset.mediaType, asset.photoCredit),
                        Modifier.fillMaxWidth().height(imageHeight), crop = false, showPhotoCredit = true,
                        imageDescription = asset.name.ifBlank { localized("Photo") }, expandOnTap = true)
                }
            }
        }
    }
}

// Credit links are external HTTP(S) destinations, never application commands.
internal fun photoCreditLink(url: String?): String? = url?.takeIf {
    runCatching {
        val uri = java.net.URI(it)
        uri.scheme?.lowercase() in setOf("http", "https") && uri.host != null && uri.userInfo == null
    }.getOrDefault(false)
}

@Composable
private fun NewsPhotoCredit(credit: PhotoCredit, id: String) {
    val prefix = newsText(R.string.news_photo_credit)
    val source = newsText(R.string.news_photo_source)
    val linkStyles = TextLinkStyles(style = SpanStyle(
        color = MaterialTheme.colorScheme.primary, textDecoration = TextDecoration.Underline))
    val text = buildAnnotatedString {
        fun linked(label: String, url: String?) {
            val destination = photoCreditLink(url)
            if (destination == null) append(label)
            else withLink(LinkAnnotation.Url(destination, linkStyles)) { append(label) }
        }
        append(prefix)
        if (credit.creators.isNotEmpty()) {
            append(" ")
            append(credit.creators.joinToString(", "))
            append(" · ")
        } else append(" ")
        linked(source, credit.sourceUrl)
        append(" · ")
        linked(credit.license, credit.licenseUrl)
        listOfNotNull(credit.modifications, credit.notice, credit.context).filter(String::isNotBlank).forEach {
            append(" · ")
            append(it)
        }
    }
    Text(text, style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp)
            .testTag("news-photo-credit-$id"))
}

@Composable
internal fun FollowingScreen(
    news: NewsPresentation,
    accountName: String,
    owned: Boolean,
    open: (NewsScreen) -> Unit,
    find: () -> Unit,
    notify: suspend (String) -> Unit,
    showHeading: Boolean,
) {
    val scope = rememberCoroutineScope()
    var officialMenu by remember { mutableStateOf(false) }
    LazyColumn(Modifier.fillMaxSize().testTag("news-following"), contentPadding = PaddingValues(vertical = 12.dp)) {
        if (showHeading) item { NewsHeading(R.string.news_following) }
        item {
            ListItem(
                headlineContent = { Text(newsText(R.string.news_today)) },
                leadingContent = { Icon(painterResource(R.drawable.ms_article), null) },
                trailingContent = { Icon(painterResource(R.drawable.ms_arrow_forward), null) },
                modifier = Modifier.clickable { open(NewsScreen.Today) }.testTag("news-today-row"),
            )
            HorizontalDivider(Modifier.padding(horizontal = 20.dp))
        }
        if (owned) item { NewsHeading(R.string.news_your_channel, section = true) }
        items(news.channels, key = { it.toString() }) { source ->
            val channel = news.feeds[source]?.page?.channel
            if (channel != null || source == news.current) {
                ListItem(
                    headlineContent = { Text(channel?.name ?: accountName) },
                    leadingContent = { Icon(painterResource(R.drawable.ms_article), null) },
                    trailingContent = { Icon(painterResource(R.drawable.ms_arrow_forward), null) },
                    modifier = Modifier.clickable { open(NewsScreen.Channel(source)) }
                        .testTag(if (source == news.current) "news-current-channel" else "news-saved-channel"),
                )
            }
        }
        items(news.websites.links, key = { "website-${it.id}-${it.generation}" }) { link ->
            ListItem(
                headlineContent = { Text(channelTitle(link, news.websites.links)) },
                leadingContent = { Icon(painterResource(R.drawable.ms_article), null) },
                trailingContent = { Icon(painterResource(R.drawable.ms_arrow_forward), null) },
                modifier = Modifier.clickable { open(NewsScreen.Website(link, XenForoTarget(link.base, null), NewsScreen.Following)) },
            )
        }
        item {
            ListItem(
                headlineContent = { Text("Basstok Inc.") },
                leadingContent = { Icon(painterResource(R.drawable.ms_article), null) },
                trailingContent = {
                    if (news.officialFollowing != null) Box {
                        IconButton({ officialMenu = true }, enabled = !news.changingOfficialFollow) {
                            Icon(painterResource(R.drawable.ms_more_vert), newsText(R.string.news_follow_options))
                        }
                        DropdownMenu(officialMenu, { officialMenu = false }) {
                            val following = news.officialFollowing == true
                            DropdownMenuItem(
                                text = { Text(newsText(if (following) R.string.news_unfollow else R.string.news_follow)) },
                                onClick = {
                                    officialMenu = false
                                    scope.launch {
                                        if (!news.setOfficialFollowing(!following)) {
                                            notify(localized("Connection failed."))
                                        }
                                    }
                                },
                            )
                        }
                    }
                },
                modifier = Modifier.clickable { open(NewsScreen.Channel(NewsSource.Official)) }.testTag("news-official-channel"),
            )
        }
        item {
            HorizontalDivider(Modifier.padding(horizontal = 20.dp))
            ListItem(
                headlineContent = { Text(newsText(R.string.news_find_channels)) },
                trailingContent = { Icon(painterResource(R.drawable.ms_arrow_forward), null) },
                modifier = Modifier.clickable(onClick = find).testTag("news-find-channels"),
            )
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun NewsFeedScreen(
    news: NewsPresentation,
    source: NewsSource?,
    state: AppState,
    openStory: (NewsSource, NewsPage, NewsStory) -> Unit,
    openWebsite: (XenForoLink, XenForoStory) -> Unit,
    compose: (Boolean) -> Unit,
    details: () -> Unit,
    modifier: Modifier = Modifier,
    nearbyFix: NearbyNewsFix? = null,
    showHeading: Boolean = true,
) {
    val scope = rememberCoroutineScope()
    val sources = source?.let(::listOf) ?: news.aggregateSources
    var topic by rememberSaveable(source?.toString()) { mutableStateOf<String?>(null) }
    val topicClient = source?.let(news::client)
    var topicPage by remember(news, source, topic, topicClient) { mutableStateOf<NewsPage?>(null) }
    var overview by remember(news, source, topic, topicClient) { mutableStateOf<NewsTopicOverview?>(null) }
    var topicOffset by remember(news, source, topic, topicClient) { mutableStateOf(0L) }
    var topicError by remember(news, source, topic, topicClient) { mutableStateOf(false) }
    var topicLoading by remember(news, source, topic, topicClient) { mutableStateOf(false) }
    var topicRefresh by remember(news, source, topic, topicClient) { mutableIntStateOf(0) }
    val visibleTopics = remember(state.labels) { state.labels.filter { it.name.isNotBlank() }.map { it.id }.toSet() }
    val selectedTopic = topic
    // Revalidate point and collection after foreground return, preserving only same-owner successes.
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, selectedTopic, topicClient) {
        var backgrounded = false
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (event == androidx.lifecycle.Lifecycle.Event.ON_STOP) backgrounded = true
            if (backgrounded && event == androidx.lifecycle.Lifecycle.Event.ON_START) {
                backgrounded = false
                topicOffset = 0
                topicRefresh++
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    suspend fun loadTopic(id: String, offset: Long = 0) {
        if (source == null || topicClient == null) return
        topicLoading = true
        try {
            // Point authorization and collection authorization are independent.
            // Revalidate on paging too, so a closed Topic cannot retain context.
            var pointFailed = false
            try {
                val nextOverview = decodeNewsTopic(topicClient.newsTopic(id), id)
                // Successful point replacement, including an absent overview, takes effect now.
                if (news.client(source) !== topicClient) return
                overview = nextOverview
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (failure.newsAccessClosed() || failure is IllegalArgumentException || failure is org.json.JSONException) throw failure
                pointFailed = true
            }
            val next = news.topic(source, id, offset)
            if (news.client(source) !== topicClient) return
            val stories = if (offset == 0L) next.stories else
                (topicPage?.stories.orEmpty() + next.stories).distinctBy { it.summary.id }.takeLast(300)
            topicPage = next.copy(stories = stories,
                initialStoryIds = if (offset == 0L) next.initialStoryIds else topicPage?.initialStoryIds.orEmpty())
            topicError = pointFailed
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (failure.newsAccessClosed() || failure is IllegalArgumentException || failure is org.json.JSONException) {
                topicPage = null; overview = null
            }
            topicError = true
        } finally { topicLoading = false }
    }
    LaunchedEffect(news, source, selectedTopic, topicClient, topicRefresh, topicOffset) {
        if (selectedTopic != null) loadTopic(selectedTopic, topicOffset)
    }
    val nativeRows: List<List<NewsFeedRow>> = sources.map { channel ->
        val page = if (selectedTopic == null) news.feeds[channel]?.page else topicPage
        if (page == null) emptyList() else {
            val visible = visibleNewsStories(news, channel, page, state)
            // The only loaded Topic directory belongs to the current Account;
            // a coincident ID from another Channel must never receive its hint.
            val ordered = if (source == null && channel == news.current && selectedTopic == null &&
                state.account?.id == page.channel.accountId && nearbyFix != null) {
                nearbyNewsOrder(page.copy(stories = visible), page.channel.accountId, state.labels, nearbyFix)
            } else visible
            ordered.map { NewsFeedRow.Native(channel, page, it) }
        }
    }
    val rows = interleaveNews(nativeRows + if (source == null)
        listOf(news.websites.rows.map { (link, story) -> NewsFeedRow.External(link, story) })
        else emptyList())
    // Linked Threads have a different card and no native first-window proof.
    // Keep them in their existing vertical positions; never skip across them
    // or turn a later continuation into another editorial group.
    val highlights = newsHighlightRange(rows.map { row ->
        row is NewsFeedRow.Native && row.story.summary.id in row.page.initialStoryIds
    })
    val canPublish = source == news.current && state.signedIn
    val loading = if (selectedTopic != null) topicLoading
        else if (source == null) news.aggregateLoading || news.aggregatePaging else news.feeds[source]?.loading == true
    val more = if (selectedTopic != null) topicPage?.nextOffset != null
        else sources.any { news.feeds[it]?.page?.nextOffset != null } || source == null && news.websites.hasMore
    val failed = if (selectedTopic != null) topicError else if (source == null)
        news.aggregateFailed || sources.any { it != NewsSource.Official && news.feeds[it]?.failed == true }
        else news.feeds[source]?.failed == true
    val hasLoaded = if (selectedTopic != null) topicPage != null
        else if (source == null) news.aggregateLoaded else news.feeds[source]?.page != null
    val date = DateFormat.getDateInstance(DateFormat.LONG, AppLocalization.presentationLocale).format(Date())
    LazyColumn(
        modifier.fillMaxSize().testTag(if (source == null) "news-today" else "news-channel"),
        contentPadding = PaddingValues(vertical = 8.dp),
    ) {
        if (source == null) {
            item {
                if (showHeading) NewsHeading(R.string.news_today)
                Text(date, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 20.dp))
                if (rows.isNotEmpty()) NewsHeading(R.string.news_top_stories, section = true)
            }
        } else if (canPublish) item {
            FlowRow(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
                verticalArrangement = Arrangement.Center, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Button(onClick = { compose(false) }, shapes = ButtonDefaults.shapes(), modifier = Modifier.testTag("news-new-story")) {
                    Icon(painterResource(R.drawable.ms_edit), null, Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(newsText(R.string.news_new_story))
                }
                FilledTonalButton(onClick = { compose(true) }, shapes = ButtonDefaults.shapes()) {
                    Icon(painterResource(R.drawable.ms_photo_camera), null, Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(newsText(R.string.news_photo_video))
                }
                IconButton(details, modifier = Modifier.testTag("news-channel-details")) { Icon(painterResource(R.drawable.ms_more_vert), newsText(R.string.news_channel_details)) }
            }
        }
        if (source == news.current && state.labels.isNotEmpty()) item {
            Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selectedTopic == null, { topic = null }, { Text(newsText(R.string.news_all_topics)) })
                state.labels.forEach { label ->
                    FilterChip(selectedTopic == label.id, { topic = label.id }, { Text(label.name) },
                        leadingIcon = { TopicDot(label.id) })
                }
            }
        }
        overview?.let { current ->
            if (selectedTopic != null && topicClient != null) item(key = "topic-overview:$selectedTopic") {
                Column(Modifier.padding(horizontal = 20.dp, vertical = 12.dp).testTag("news-topic-overview"),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    NewsMarkdown(current.body, topicClient.baseUrl)
                    NewsInlineMedia(topicClient, current.mediaLinks)
                    val updated = runCatching {
                        DateFormat.getDateInstance(DateFormat.MEDIUM, AppLocalization.presentationLocale)
                            .format(Date.from(java.time.Instant.parse(current.updatedAt)))
                    }.getOrDefault("")
                    if (updated.isNotBlank()) Text(
                        androidx.compose.ui.res.stringResource(R.string.news_topic_updated, updated),
                        style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        val before = highlights?.first ?: rows.size
        itemsIndexed(rows.take(before), key = { _, row -> row.key }) { index, row ->
            NewsFeedCard(news, row, source == null && index == 0, openStory, openWebsite)
        }
        highlights?.let { range ->
            item(key = "news-highlights:${selectedTopic.orEmpty()}") {
                val slides = rows.subList(range.first, range.last + 1)
                val pager = rememberPagerState { slides.size }
                // Stock snapping and nested scrolling, with a small native
                // next-page peek. No autoplay, extra prefetch or gesture layer.
                HorizontalPager(
                    state = pager,
                    modifier = Modifier.fillMaxWidth().testTag("news-highlights"),
                    // Keep the normal full-width reading measure whenever
                    // the device has an enlarged text preference.
                    contentPadding = PaddingValues(end = if (LocalDensity.current.fontScale > 1f) 0.dp else 40.dp),
                    verticalAlignment = Alignment.Top,
                    key = { slides[it].key },
                ) { index ->
                    val slide = slides[index] as NewsFeedRow.Native
                    val tone = if (slide.source == news.current && slide.page.channel.accountId == state.account?.id) {
                        newsHighlightTopic(selectedTopic, slide.story.summary.labels, visibleTopics)
                    } else null
                    NewsStoryCard(news, slide.source, slide.page.channel, slide.story,
                        lead = source == null && range.first + index == 0, highlightTopic = tone) {
                        openStory(slide.source, slide.page, slide.story)
                    }
                }
            }
            items(rows.drop(range.last + 1), key = { it.key }) { row ->
                NewsFeedCard(news, row, false, openStory, openWebsite)
            }
        }
        if (rows.isEmpty() && !failed && !more) item {
            if (loading || !hasLoaded) Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator()
            } else NewsListMessage(R.string.news_empty)
        }
        if (failed) item {
            NewsListMessage(R.string.news_load_error) {
                if (selectedTopic != null) { topicOffset = 0; topicRefresh++ }
                else if (source == null) scope.launch { news.refresh() }
                else scope.launch { news.load(source) }
            }
        }
        if (more) item {
            TextButton(
                onClick = {
                    if (selectedTopic != null) topicPage?.nextOffset?.let { topicOffset = it }
                    else if (source == null) scope.launch { news.more() }
                    else scope.launch { news.load(source, more = true) }
                },
                enabled = !loading, modifier = Modifier.padding(start = 12.dp).testTag("news-load-more"),
            ) { Text(localized("Load more")) }
        }
    }
}


// One contiguous group of three or four currently eligible first-window rows.
internal fun newsHighlightRange(eligible: List<Boolean>): IntRange? {
    var length = 0
    for (index in eligible.indices) {
        length = if (eligible[index]) length + 1 else 0
        if (length == 3) return (index - 2)..(if (eligible.getOrNull(index + 1) == true) index + 1 else index)
    }
    return null
}

internal fun visibleNewsStories(news: NewsPresentation, source: NewsSource, page: NewsPage, state: AppState): List<NewsStory> =
    page.stories.filter { row -> source != news.current || row.summary.author.memberId?.let {
        MemberIdentity(page.channel.accountId, it) in state.accountSafety?.blockedMembers.orEmpty()
    } != true }

private sealed interface NewsFeedRow {
    val key: String
    data class Native(val source: NewsSource, val page: NewsPage, val story: NewsStory) : NewsFeedRow {
        override val key get() = "$source:${page.channel.accountId}:${story.summary.id}"
    }
    data class External(val link: XenForoLink, val story: XenForoStory) : NewsFeedRow {
        override val key get() = "website:${link.id}:${link.generation}:${story.target.thread}"
    }
}
private fun channelTitle(link: XenForoLink, links: List<XenForoLink>): String =
    if (link.sourceName != null && links.count { it.base == link.base } > 1) "${link.name} · ${link.sourceName}"
    else link.name

@Composable
private fun NewsFeedCard(
    news: NewsPresentation, row: NewsFeedRow, lead: Boolean,
    openStory: (NewsSource, NewsPage, NewsStory) -> Unit,
    openWebsite: (XenForoLink, XenForoStory) -> Unit,
) {
    when (row) {
        is NewsFeedRow.Native -> NewsStoryCard(news, row.source, row.page.channel, row.story, lead) {
            openStory(row.source, row.page, row.story)
        }
        is NewsFeedRow.External -> Card(
            onClick = { openWebsite(row.link, row.story) },
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 5.dp),
        ) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(channelTitle(row.link, news.websites.links), style = MaterialTheme.typography.labelLarge)
                Text(row.story.title, style = if (lead) MaterialTheme.typography.headlineSmallEmphasized else MaterialTheme.typography.titleLargeEmphasized)
                row.story.excerpt?.let { Text(it, style = MaterialTheme.typography.bodyMedium, maxLines = 3, overflow = TextOverflow.Ellipsis) }
            }
        }
    }
}

// A feed supplies ordinary Topic references in Story order. Only its own visible directory resolves them.
internal fun newsHighlightTopic(active: String?, labels: List<Reference>, visible: Set<String>): String? =
    active?.takeIf(visible::contains) ?: labels.firstOrNull { it.id in visible }?.id

@Composable
private fun NewsStoryCard(
    news: NewsPresentation, source: NewsSource, channel: NewsChannel, story: NewsStory, lead: Boolean,
    highlightTopic: String? = null, open: () -> Unit,
) {
    val summary = story.summary
    val origin = news.client(source)?.baseUrl.orEmpty()
    val excerpt = remember(summary.excerpt, origin) { newsPreviewText(summary.excerpt, origin) }
    val title = summary.title.ifBlank { contentHeading("", excerpt) }
    Card(
        onClick = open,
        modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 5.dp).testTag("content-${summary.id}"),
        colors = if (highlightTopic == null) CardDefaults.cardColors()
            else CardDefaults.cardColors(contentColor = MaterialTheme.colorScheme.onSurface),
    ) {
        story.media?.let { media ->
            if (media.type.startsWith("image/")) {
                NewsImage(news, source, channel.accountId, media,
                    Modifier.fillMaxWidth().aspectRatio(if (lead) 16f / 9f else 4f / 3f))
            } else {
                val icon = when {
                    media.type.startsWith("video/") -> R.drawable.ms_videocam
                    media.type.startsWith("audio/") -> R.drawable.ms_graphic_eq
                    else -> R.drawable.ms_attach_file
                }
                val label = when {
                    media.type.startsWith("video/") -> newsText(R.string.news_video)
                    media.type.startsWith("audio/") -> localized("Audio")
                    media.type == "application/pdf" -> newsText(R.string.news_media_pdf)
                    else -> localized("Attachment")
                }
                ListItem(leadingContent = { Icon(painterResource(icon), null) }) { Text(label) }
            }
        }
        val copySurface = if (highlightTopic == null) Modifier else Modifier.background(
            topicAccent(highlightTopic).copy(alpha = 0.16f).compositeOver(CardDefaults.cardColors().containerColor))
        Column(Modifier.fillMaxWidth().then(copySurface).testTag("story-copy-${summary.id}").padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Text(channel.name, style = MaterialTheme.typography.labelLargeEmphasized,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (title.isNotBlank() && (summary.title.isNotBlank() || excerpt.isNotBlank())) {
                Text(title, style = if (lead) MaterialTheme.typography.headlineSmallEmphasized else MaterialTheme.typography.titleLargeEmphasized,
                    maxLines = 3, overflow = TextOverflow.Ellipsis)
            }
            if (summary.title.isNotBlank() && excerpt.isNotBlank()) {
                Text(excerpt, style = MaterialTheme.typography.bodyMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                val date = relative(summary.createdAt)
                if (date.isNotBlank()) Text(date, style = MaterialTheme.typography.labelMedium, modifier = Modifier.weight(1f))
                Icon(painterResource(R.drawable.ms_chat_bubble), newsText(R.string.news_replies), Modifier.size(16.dp))
                Text(summary.commentCount.toString(), style = MaterialTheme.typography.labelMedium)
            }
        }
    }
}

@Composable
internal fun NewsArticleHeading(channel: String?, title: String) {
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        if (!channel.isNullOrBlank()) Text(channel, color = MaterialTheme.colorScheme.primary,
            style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
        if (title.isNotBlank()) Text(title, style = MaterialTheme.typography.displaySmallEmphasized,
            textAlign = TextAlign.Center, modifier = Modifier.padding(vertical = 12.dp).semantics { heading() })
    }
}

private data class NewsRootMetadata(val assets: Map<String, Asset?> = emptyMap(), val complete: Boolean = true)

@Composable
internal fun RemoteNewsStory(news: NewsPresentation, target: NewsScreen.Story,
    initialAvailability: ((Boolean) -> Unit)? = null) {
    val client = news.client(target.source)
    val scope = rememberCoroutineScope()
    var article by remember(target, client) { mutableStateOf<Content?>(null) }
    var replies by remember(target, client) { mutableStateOf<Page<Comment>?>(null) }
    var failed by remember(target, client) { mutableStateOf(false) }
    var loading by remember(target, client) { mutableStateOf(false) }
    var attempt by remember(target, client) { mutableIntStateOf(0) }
    val reportInitialAvailability by rememberUpdatedState(initialAvailability)
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle, target, client) {
        var backgrounded = false
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event ->
            if (event == androidx.lifecycle.Lifecycle.Event.ON_STOP) backgrounded = true
            if (backgrounded && event == androidx.lifecycle.Lifecycle.Event.ON_START) {
                backgrounded = false
                attempt++
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val page = news.feeds[target.source]?.page
    val sourceMatches = page?.channel?.accountId == target.accountId && client != null
    LaunchedEffect(target, client, sourceMatches, attempt) {
        if (!sourceMatches || client == null) {
            article = null
            replies = null
            reportInitialAvailability?.invoke(false)
            return@LaunchedEffect
        }
        loading = true
        failed = false
        try {
            if (target.source == NewsSource.Official) {
                val context = client.newsOfficialContext()
                require(context.getString("account_id") == target.accountId &&
                    context.getString("authentication_origin") == OfficialNewsOrigin)
            }
            val current = client.content(target.id)
            require(current.id == target.id)
            if (target.source == NewsSource.Official && com.basstok.app.model.SystemLabel.Featured !in current.systemLabels) {
                article = null
                replies = null
                failed = true
                reportInitialAvailability?.invoke(false)
                return@LaunchedEffect
            }
            article = current
            reportInitialAvailability?.invoke(true)
            replies = client.comments(target.id)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.newsAccessClosed() || failure is IllegalArgumentException || failure is org.json.JSONException) {
                article = null
                replies = null
            }
            failed = true
            if (article == null) reportInitialAvailability?.invoke(false)
        } finally {
            loading = false
        }
    }
    val story = article?.takeIf { sourceMatches }
    if (story == null) {
        if (failed || !sourceMatches) NewsListMessage(R.string.news_story_unavailable) { attempt++ }
        else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        return
    }
    val lead = page?.stories?.firstOrNull { it.summary.id == target.id }?.media
    val layout = remember(story.body, story.assetIds) { newsRootImageLayout(story.body, story.assetIds) }
    val galleryLead = newsRootGalleryLead(layout, story.assetIds)
    val candidates = galleryLead?.let { listOf(it) + layout.attachments }
    // Classify only the existing exact root references, and stop at the
    // first mixed/unavailable entry. No photo payload is requested here.
    val metadata by key(target, client, candidates, story.updatedAt) {
        produceState(NewsRootMetadata(complete = candidates == null || client == null)) {
            if (candidates != null && client != null) {
                val resolved = linkedMapOf<String, Asset?>()
                for (id in candidates) {
                    val asset = readNewsAsset(client, id)
                    resolved[id] = asset
                    // The positioned lead can render immediately, without a
                    // second request or waiting for the trailing metadata.
                    if (id == galleryLead) value = NewsRootMetadata(resolved.toMap(), complete = false)
                    if (asset?.isNewsGalleryPhoto(id) != true) break
                }
                value = NewsRootMetadata(resolved)
            }
        }
    }
    val gallery = if (metadata.complete) newsRootPhotoGallery(layout, story.assetIds, metadata.assets) else emptyList()
    LazyColumn(
        Modifier.fillMaxSize().widthIn(max = 760.dp).testTag("content-detail"),
        contentPadding = PaddingValues(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            NewsArticleHeading(page?.channel?.name, story.title)
            val author = story.authorLabel.takeUnless { target.source == NewsSource.Official &&
                story.author.memberId == null && story.author.displayName.isNullOrBlank() }
            val byline = listOfNotNull(author, relative(story.createdAt)).filter(String::isNotBlank).joinToString(" · ")
            if (byline.isNotEmpty()) Text(byline, style = MaterialTheme.typography.labelMedium,
                textAlign = TextAlign.Center, modifier = Modifier.fillMaxWidth())
        }
        if (metadata.complete && gallery.isEmpty()) items(layout.attachments, key = { "root:$it" }) { id ->
            val resolved = metadata.assets
            RemoteNewsAsset(news, target, id, lead?.takeIf { it.id == id },
                resolved = resolved[id], metadataResolved = resolved.containsKey(id))
        }
        itemsIndexed(layout.blocks, key = { index, block ->
            when (block) {
                is NewsBodyBlock.Prose -> "prose:$index"
                is NewsBodyBlock.Image -> "positioned:${block.id}"
            }
        }) { _, block ->
            when (block) {
                is NewsBodyBlock.Prose -> if (client != null) NewsMarkdown(block.text, client.baseUrl)
                is NewsBodyBlock.Image -> if (block.id != galleryLead || metadata.complete || metadata.assets.containsKey(block.id)) {
                    RemoteNewsAsset(news, target, block.id, imageDescription = block.alt,
                        resolved = metadata.assets[block.id], metadataResolved = metadata.assets.containsKey(block.id))
                }
            }
        }
        if (gallery.isNotEmpty()) item(key = "root-photo-gallery") {
            NewsPhotoGallery(news, target.source, target.accountId, gallery)
        }
        else if (!metadata.complete) item {
            Text(localized("Loading attachment…"), style = MaterialTheme.typography.bodySmall)
        }
        if (story.mediaLinks.isNotEmpty() && client != null) item {
            NewsInlineMedia(client, story.mediaLinks, story.assetIds)
        }
        item { NewsHeading(R.string.news_replies, section = true) }
        val ordered = commentThread(replies?.items.orEmpty().asReversed())
        items(ordered, key = { it.comment.id }) { reply ->
            Column(Modifier.padding(start = (minOf(reply.depth, 3) * 16).dp, top = 6.dp, bottom = 6.dp)) {
                Text(reply.comment.authorLabel, style = MaterialTheme.typography.labelLarge)
                Text(reply.comment.body, style = MaterialTheme.typography.bodyLarge)
                reply.comment.assetIds.distinct().forEach { id -> RemoteNewsAsset(news, target, id) }
                HorizontalDivider()
            }
        }
        if (replies?.nextOffset != null && client != null) item {
            TextButton(enabled = !loading, onClick = {
                val offset = replies?.nextOffset ?: return@TextButton
                loading = true
                scope.launch {
                    try {
                        val next = client.comments(story.id, offset)
                        replies = next.copy(items = (replies?.items.orEmpty() + next.items).distinctBy(Comment::id).takeLast(500))
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (failure: Exception) {
                        if (failure.newsAccessClosed()) { article = null; replies = null }
                        failed = true
                    } finally { loading = false }
                }
            }) { Text(newsText(R.string.news_earlier_replies)) }
        }
        if (failed) item { NewsListMessage(R.string.news_load_error) { attempt++ } }
    }
}

@Composable
private fun RemoteNewsAsset(news: NewsPresentation, target: NewsScreen.Story,
    id: String, known: NewsMedia? = null, imageDescription: String? = null,
    resolved: Asset? = null, metadataResolved: Boolean = false) {
    val client = news.client(target.source) ?: return
    val asset = if (metadataResolved) resolved else {
        val fetched by produceState<Asset?>(null, client, id) { value = readNewsAsset(client, id) }
        fetched
    }
    val media = asset?.let { NewsMedia(id, it.mediaType, it.photoCredit) }
        ?: known?.takeIf { imageDescription == null }
    if (media == null) {
        imageDescription?.takeIf(String::isNotBlank)?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
        return
    }
    when {
        media.type.startsWith("image/") ->
            NewsImage(news, target.source, target.accountId, media, Modifier.fillMaxWidth().aspectRatio(4f / 3f), crop = false,
                showPhotoCredit = true, imageDescription = imageDescription)
        media.type == "application/pdf" -> asset?.let { NewsOwnedPdf(client, it) }
        media.type.startsWith("video/") || media.type.startsWith("audio/") ->
            asset?.let { NewsMediaPlayer(it, client.assetPlayback(id)) }
        imageDescription != null -> asset?.let { Text(it.name, style = MaterialTheme.typography.bodyMedium) }
    }
}

private suspend fun readNewsAsset(client: BasstokApi, id: String): Asset? = try {
    client.asset(id).takeIf { it.id == id }
} catch (cancelled: CancellationException) { throw cancelled }
catch (_: Exception) { null }

@Composable
internal fun NewsHeading(id: Int, section: Boolean = false) {
    Text(newsText(id), style = if (section) MaterialTheme.typography.titleLargeEmphasized else MaterialTheme.typography.displaySmallEmphasized,
        modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = if (section) 8.dp else 10.dp, bottom = 4.dp)
            .semantics { heading() })
}

@Composable
internal fun NewsListMessage(id: Int, retry: (() -> Unit)? = null) {
    Column(Modifier.fillMaxWidth().padding(24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text(newsText(id), color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
        retry?.let { TextButton(it) { Text(localized("Retry")) } }
    }
}

@Composable
internal fun newsText(id: Int): String = androidx.compose.ui.res.stringResource(id)

@Composable
internal fun NewsWorkspace(
    news: NewsPresentation,
    screen: NewsScreen,
    state: AppState,
    model: BasstokViewModel,
    feedState: SaveableStateHolder,
    openingStoryId: String?,
    ownsChannel: Boolean,
    openStory: (NewsSource, NewsPage, NewsStory) -> Unit,
    open: (NewsScreen) -> Unit,
    compose: (Boolean) -> Unit,
    details: () -> Unit,
    find: () -> Unit,
    account: () -> Unit,
    notify: suspend (String) -> Unit,
    nearbyFix: NearbyNewsFix? = null,
    back: () -> Unit,
    initialWelcomeResult: ((NewsScreen.Story, Boolean) -> Unit)? = null,
) {
    if (state.destination == Destination.Search) {
        SearchSurface(state, model, back)
        return
    }
    if (state.account == null) {
        NewsListMessage(R.string.news_load_error)
        return
    }
    if (screen is NewsScreen.Website && state.destination == Destination.Communities) {
        val client = news.client(news.current) ?: return
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
            Box(Modifier.widthIn(max = 760.dp).fillMaxSize()) {
                XenForoNewsScreen(client, screen.link, screen.target, channelTitle(screen.link, news.websites.links),
                    { next -> open(NewsScreen.Website(screen.link, next, screen)) }, news.websites.contains(screen.link))
            }
        }
        return
    }
    val currentStory = state.destination == Destination.Home &&
        (state.selectedContent != null || openingStoryId != null || state.highlightedCommentId != null)
    val reader = currentStory || screen is NewsScreen.Story
    val feed: @Composable (Modifier) -> Unit = { modifier ->
        val channel = when (screen) {
            is NewsScreen.Channel -> screen.source
            is NewsScreen.Story -> (screen.from as? NewsScreen.Channel)?.source
            else -> null
        }
        val following = screen == NewsScreen.Following && !currentStory
        val showHeading = reader || state.destination != Destination.Communities
        feedState.SaveableStateProvider(if (following) "following" else channel?.toString() ?: "today") {
            if (following) FollowingScreen(news, state.account.name, ownsChannel, open, find, notify, showHeading)
            else NewsFeedScreen(news, channel, state, openStory, { link, story ->
                open(NewsScreen.Website(link, story.target, screen))
            }, compose, details, modifier, nearbyFix, showHeading)
        }
    }
    val article: @Composable () -> Unit = {
        if (currentStory) {
            if (state.selectedContent == null) {
                Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    if (state.busy) CircularProgressIndicator()
                    else NewsListMessage(R.string.news_story_unavailable)
                }
            } else ContentDetail(state, model, account, news)
        } else if (screen is NewsScreen.Story) {
            RemoteNewsStory(news, screen, initialWelcomeResult?.let { report ->
                { available -> report(screen, available) }
            })
        }
    }
    // Discovery before selection is its own reading surface. Once a Story
    // is opened, the stock list-detail scaffold presents the originating feed
    // alongside the reader wherever the current Android window permits.
    if (reader) NativeListDetail(detailSelected = true, list = { feed(Modifier) }) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
            Box(Modifier.widthIn(max = 760.dp).fillMaxSize()) { article() }
        }
    } else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        Box(Modifier.widthIn(max = 760.dp).fillMaxSize()) { feed(Modifier) }
    }
}

@Composable
internal fun FindNewsChannels(state: AppState, model: BasstokViewModel, close: () -> Unit) {
    AlertDialog(
        onDismissRequest = close,
        title = { Text(newsText(R.string.news_find_channels)) },
        text = { Column(Modifier.verticalScroll(rememberScrollState())) {
            BasstokAddressFields(state, model, opened = close)
        } },
        confirmButton = { TextButton(close) { Text(localized("Done")) } },
    )
}

@Composable
internal fun ChannelDetailsDialog(news: NewsPresentation, state: AppState, model: BasstokViewModel, close: () -> Unit, onChanged: () -> Unit) {
    val client = news.client(news.current) ?: return
    val scope = rememberCoroutineScope()
    val fence = model.presentationAuthorityFence()
    val owner = model.communicationOwner()
    var isManager by remember(news, fence) { mutableStateOf(false) }
    var statisticsOpen by remember(news, fence) { mutableStateOf(false) }
    var statisticsDenied by remember(news, fence) { mutableStateOf(false) }
    var name by remember(news) { mutableStateOf(state.account?.name.orEmpty()) }
    var audience by remember(news) { mutableStateOf(nativeAudience(state.account?.systemLabels.orEmpty())) }
    var initialName by remember(news) { mutableStateOf(name) }
    var initialAudience by remember(news) { mutableStateOf(audience) }
    var isManaging by remember(news) { mutableStateOf(false) }
    var saving by remember(news) { mutableStateOf(false) }
    var error by remember(news) { mutableStateOf(false) }
    LaunchedEffect(news, fence) {
        try {
            val profile = model.currentMemberProfile()
            isManager = profile.id == owner?.memberId && com.basstok.app.model.SystemLabel.Manager in profile.systemLabels
            if (isManager) {
                val account = client.account(news.current.accountId)
                name = account.name
                audience = nativeAudience(account.systemLabels)
                initialName = name
                initialAudience = audience
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { error = true }
    }
    val statisticsAllowed = isManager && owner != null && owner.accountId == news.current.accountId &&
        state.canReadChannelStatistics()
    LaunchedEffect(statisticsAllowed) { if (!statisticsAllowed) statisticsOpen = false }
    if (statisticsAllowed && statisticsOpen && owner != null) {
        ChannelStatisticsScreen(model, owner, fence, close = { statisticsOpen = false },
            accessClosed = { statisticsDenied = true })
        return
    }
    AlertDialog(
        onDismissRequest = { if (!saving) close() },
        title = { Text(newsText(if (isManaging) R.string.news_manage_channel else R.string.news_channel_details)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(state.serverUrl, color = MaterialTheme.colorScheme.onSurfaceVariant)
                if (isManaging) {
                    OutlinedTextField(name, { name = it.take(128) }, label = { Text(localized("Name")) },
                        singleLine = true, enabled = !saving)
                    NewsAudienceMenu(audience, { audience = it }, !saving)
                    if (statisticsAllowed && !statisticsDenied) {
                        HorizontalDivider()
                        ListItem(headlineContent = { Text(localized("Statistics")) },
                            trailingContent = { Icon(painterResource(R.drawable.ms_arrow_forward), null) },
                            modifier = Modifier.clickable(enabled = !saving) { statisticsOpen = true }
                                .testTag("news-channel-statistics"))
                    }
                } else if (name.isNotBlank()) {
                    Text(name, style = MaterialTheme.typography.titleMedium)
                    Text(newsAudienceName(audience))
                }
                if (error) Text(newsText(R.string.news_load_error), color = MaterialTheme.colorScheme.error)
            }
        },
        dismissButton = { TextButton(close, enabled = !saving) { Text(localized("Cancel")) } },
        confirmButton = {
            if (isManaging) Button(enabled = !saving && name.isNotBlank() &&
                (name.trim() != initialName || audience != initialAudience), onClick = {
                    saving = true
                    error = false
                    scope.launch {
                        try {
                            if (name.trim() != initialName) {
                                model.renameNewsChannel(name.trim())
                                initialName = name.trim()
                                onChanged()
                            }
                            if (audience != initialAudience) {
                                model.setNewsChannelAudience(audience)
                                initialAudience = audience
                                onChanged()
                            }
                            close()
                        } catch (cancelled: CancellationException) { throw cancelled }
                        catch (_: Exception) { error = true }
                        finally { saving = false }
                    }
                }) { Text(localized("Save")) }
            else if (isManager) TextButton({ isManaging = true }, modifier = Modifier.testTag("news-manage-channel")) { Text(newsText(R.string.news_manage_channel)) }
            else TextButton(close) { Text(localized("Done")) }
        },
    )
}
