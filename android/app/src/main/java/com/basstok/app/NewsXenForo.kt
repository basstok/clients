package com.basstok.app

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.basstok.app.api.BasstokApi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.net.URI

internal data class XenForoLink(
    val id: String, val generation: String, val base: String, val name: String, val sourceName: String?,
) {
    fun contains(locator: String): Boolean {
        val root = URI(base)
        val route = newsHttps(locator) ?: return false
        val path = root.path.trimEnd('/')
        return route.host.equals(root.host, ignoreCase = true) &&
            (route.path == path || route.path.startsWith("$path/"))
    }
}

internal data class XenForoTarget(val url: String, val thread: String?)
internal data class XenForoStory(val target: XenForoTarget, val title: String, val excerpt: String?)
private data class XenForoPost(val id: String, val byline: String, val body: String)
private data class XenForoPage(
    val target: XenForoTarget, val title: String, val entries: List<XenForoStory>,
    val opening: XenForoPost?, val replies: List<XenForoPost>, val previous: String?, val next: String?,
    val quoteIds: Set<String>?,
)

private enum class XenForoPostsSection(val wire: String) {
    Channel("channel"), Watched("watched"), Participation("participation"),
}
private data class XenForoFeed(val rows: List<XenForoStory>, val cursor: String?)
private fun newsHttps(input: String): URI? = input.takeIf { it.length in 1..4096 }?.let { value ->
    runCatching { URI(value) }.getOrNull()?.takeIf {
        it.scheme == "https" && !it.host.isNullOrBlank() && it.port in listOf(-1, 443) &&
            it.userInfo == null && it.normalize() == it
    }
}
private val websiteDigest = Regex("[a-f0-9]{64}")
private val sourceThreadId = Regex("[1-9][0-9]{0,19}")
private val sourcePostId = Regex("post-[1-9][0-9]{0,19}")
private fun JSONObject.optionalText(name: String) = if (isNull(name)) null else getString(name)
private fun JSONArray.objects(maximum: Int): List<JSONObject> {
    require(length() <= maximum)
    return List(length(), ::getJSONObject)
}
private fun decodeXenForoLink(value: JSONObject): XenForoLink? {
    require(value.getString("source") == "xenforo")
    if (value.getString("read_mode") != "server") return null
    val id = value.getString("id")
    val generation = value.getString("generation")
    val base = value.getString("base_url")
    val name = value.getString("name")
    val source = value.optionalText("source_name")
    require(websiteDigest.matches(id) && websiteDigest.matches(generation) && name.length in 1..256 &&
        (source == null || source.length in 1..256))
    require(newsHttps(base)?.let { it.rawQuery == null && it.rawFragment == null } == true)
    return XenForoLink(id, generation, base, name, source)
}

private fun XenForoLink.entry(value: JSONObject): XenForoStory? {
    val resource = value.optJSONObject("resource")
    val thread = resource?.let {
        if (it.getString("type") != "xenforo_thread") return null
        it.getString("value").also { id -> require(sourceThreadId.matches(id)) }
    }
    val locator = value.getString("url")
    if (!contains(locator)) return null
    val title = value.getString("label")
    val excerpt = value.optionalText("excerpt")
        ?: value.optJSONObject("presentation")?.optionalText("preview")
    require(title.length in 1..256 && (excerpt == null || excerpt.length <= 512))
    return XenForoStory(XenForoTarget(locator, thread), title, excerpt)
}


// The installation, generation, source Thread and source locator stay explicit.
internal class XenForoNews(
    private val client: BasstokApi, private val account: String, private val member: String?,
) {
    var links by mutableStateOf<List<XenForoLink>>(emptyList())
        private set
    private val feeds = mutableStateMapOf<Pair<XenForoLink, XenForoPostsSection>, XenForoFeed>()

    val rows: List<Pair<XenForoLink, XenForoStory>> get() = interleaveNews(links.map { link ->
        interleaveNews(XenForoPostsSection.entries.map { feeds[link to it]?.rows.orEmpty() })
            .distinctBy { it.target.thread }.map { link to it }
    })
    val hasMore: Boolean get() = feeds.values.any { it.cursor != null }
    fun contains(link: XenForoLink): Boolean = links.any { it == link }

    suspend fun refresh() {
        // The public Free release reads native Channels only. Do not fetch
        // connected third-party content just to hide it in the renderer.
        if (BuildConfig.PUBLIC_FREE_RELEASE || member == null) return
        try {
            val current = client.newsWebsiteLinks().objects(8).mapNotNull(::decodeXenForoLink)
            links = current
            (feeds.keys - current.toSet().flatMap { link -> XenForoPostsSection.entries.map { link to it } }.toSet())
                .forEach(feeds::remove)
            // Keep source work bounded independently of the native page count.
            current.forEach { link ->
                coroutineScope {
                    val root = async { load(link, XenForoPostsSection.Channel) }
                    val watched = async { load(link, XenForoPostsSection.Watched) }
                    load(link, XenForoPostsSection.Participation)
                    root.await()
                    watched.await()
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.newsAccessClosed()) { links = emptyList(); feeds.clear() }
        }
    }

    suspend fun more() {
        feeds.keys.toList().forEach { (link, section) ->
            if (feeds[link to section]?.cursor != null) load(link, section, more = true)
        }
    }

    private suspend fun load(link: XenForoLink, section: XenForoPostsSection, more: Boolean = false) {
        val key = link to section
        val before = feeds[key]
        val cursor = if (more) before?.cursor ?: return else null
        try {
            val page = client.newsWebsitePosts(section.wire, link.id, link.generation, cursor)
            page.requireNewsOwner(account, member)
            val next = page.optionalText("next_cursor")
            require(next == null || (next.length in 1..4096 && next != cursor))
            val rows = page.getJSONArray("items").objects(20).mapNotNull { item ->
                require(decodeXenForoLink(item.getJSONObject("website")) == link)
                link.entry(item.getJSONObject("reference"))?.takeIf { it.target.thread != null }
            }
            if (contains(link)) feeds[key] = XenForoFeed(
                ((if (more) before?.rows.orEmpty() else emptyList()) + rows).distinctBy { it.target.thread }.takeLast(150),
                next,
            )
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.newsAccessClosed()) feeds.remove(key)
        }
    }
}

private suspend fun BasstokApi.xenForoPage(link: XenForoLink, requested: XenForoTarget): XenForoPage {
    require(link.contains(requested.url))
    val input = JSONObject().put("generation", link.generation).put("url", requested.url)
    requested.thread?.let { input.put("resource", JSONObject().put("type", "xenforo_thread").put("value", it)) }
    val page = newsWebsiteRead(link.id, input)
    require(page.getString("source") == "xenforo" && page.getString("read_mode") == "server")
    if (page.getString("state") != "ready") throw SourceUnavailable()
    val locator = page.getString("url")
    require(link.contains(locator))
    val title = page.getString("title").also { require(it.length <= 256) }
    val previous = page.optionalText("previous")?.takeIf(link::contains)
    val next = page.optionalText("next")?.takeIf(link::contains)
    return when (page.getString("kind")) {
        "forum_index", "category", "forum" -> {
            require(requested.thread == null)
            XenForoPage(XenForoTarget(locator, null), title,
                page.getJSONArray("entries").objects(250).mapNotNull(link::entry).distinctBy { it.target },
                null, emptyList(), previous, next, null)
        }
        "discussion" -> {
            val resource = page.getJSONObject("resource")
            val thread = resource.getString("value")
            require(resource.getString("type") == "xenforo_thread" && sourceThreadId.matches(thread) &&
                (requested.thread == null || requested.thread == thread))
            val posts = page.getJSONArray("messages").objects(100).map { item ->
                val source = item.getJSONObject("source")
                val id = source.getString("value")
                val byline = item.getString("author_name")
                val body = item.getString("body")
                require(source.getString("type") == "xenforo_post" && sourcePostId.matches(id) &&
                    byline.length in 1..256 && body.length <= 65_536)
                XenForoPost(id, byline, body)
            }
            require(posts.distinctBy(XenForoPost::id).size == posts.size)
            val openingId = page.optJSONObject("first_post")?.getString("value")
            val quoteIds = page.optJSONObject("reply")?.let {
                require(it.getString("type") == "xenforo_thread_reply" && it.getJSONObject("thread").getString("value") == thread)
                it.getJSONArray("quotable_posts").objects(100).map { quote ->
                    quote.getString("value").also { id -> require(sourcePostId.matches(id)) }
                }.toSet()
            }
            XenForoPage(XenForoTarget(locator, thread), title, emptyList(), posts.firstOrNull { it.id == openingId },
                posts.filterNot { it.id == openingId }, previous, next, quoteIds)
        }
        else -> throw SourceUnavailable()
    }
}

private class SourceUnavailable : RuntimeException()

@Composable
internal fun XenForoNewsScreen(
    client: BasstokApi, link: XenForoLink, target: XenForoTarget, channelName: String,
    open: (XenForoTarget) -> Unit, allowed: Boolean,
) {
    val scope = rememberCoroutineScope()
    val uriHandler = LocalUriHandler.current
    var page by remember(target, link) { mutableStateOf<XenForoPage?>(null) }
    var failed by remember(target, link) { mutableStateOf(false) }
    var sending by remember(target, link) { mutableStateOf(false) }
    var recheck by remember(target, link) { mutableStateOf(false) }
    var confirmation by remember(target, link) { mutableStateOf(false) }
    var reply by remember(target, link) { mutableStateOf("") }
    var quote by remember(target, link) { mutableStateOf<XenForoPost?>(null) }
    var reload by remember(target, link) { mutableIntStateOf(0) }
    LaunchedEffect(client, link, target, reload, allowed) {
        if (!allowed) { page = null; return@LaunchedEffect }
        try {
            page = client.xenForoPage(link, target)
            failed = false
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.newsAccessClosed() || failure is SourceUnavailable || failure is IllegalArgumentException) page = null
            failed = true
        }
    }
    val current = page?.takeIf { allowed }
    if (current == null) {
        if (failed || !allowed) Column(Modifier.padding(20.dp)) {
            NewsListMessage(R.string.news_story_unavailable) { reload++ }
            if (allowed && link.contains(target.url)) TextButton({ uriHandler.openUri(target.url) }) {
                Text(newsText(R.string.news_open_website))
            }
        } else Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        return
    }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { NewsArticleHeading(channelName, current.title) }
        current.opening?.let { opening -> item { XenForoReplyRow(opening, showQuote = false) {} } }
        items(current.entries, key = { it.target.url + it.target.thread.orEmpty() }) { entry ->
            ListItem(headlineContent = { Text(entry.title) },
                supportingContent = entry.excerpt?.let { { Text(it, maxLines = 2, overflow = TextOverflow.Ellipsis) } },
                trailingContent = { Icon(painterResource(R.drawable.ms_arrow_forward), null) },
                modifier = Modifier.clickable { open(entry.target) })
        }
        if (current.replies.isNotEmpty()) item { NewsHeading(R.string.news_replies, section = true) }
        items(current.replies, key = XenForoPost::id) { post ->
            XenForoReplyRow(post, !recheck && post.id in current.quoteIds.orEmpty() && link.sourceName != null) {
                quote = post
            }
        }
        if (current.previous != null || current.next != null) item {
            Row {
                current.previous?.let { TextButton({ open(current.target.copy(url = it)) }) { Text(localized("Previous")) } }
                current.next?.let { TextButton({ open(current.target.copy(url = it)) }) { Text(localized("Next")) } }
            }
        }
        if (current.quoteIds != null && current.target.thread != null && link.sourceName != null && !recheck) item {
            quote?.let { TextButton({ quote = null }) { Text(localized("Replying to {0}", it.byline)) } }
            OutlinedTextField(reply, { reply = it }, label = { Text(newsText(R.string.news_write_reply)) },
                modifier = Modifier.fillMaxWidth(), enabled = !sending)
            Button({ confirmation = true }, enabled = !sending && reply.isNotBlank() && reply.toByteArray().size <= 16_384) {
                Text(localized("Reply"))
            }
        }
        if (recheck) item {
            Text(newsText(R.string.news_source_unconfirmed), color = MaterialTheme.colorScheme.onSurfaceVariant)
            TextButton({ uriHandler.openUri(current.target.url) }) { Text(newsText(R.string.news_open_website)) }
        } else if (failed) item { NewsListMessage(R.string.news_load_error) { reload++ } }
    }
    if (confirmation) AlertDialog(
        onDismissRequest = { confirmation = false },
        title = { Text(localized("Reply")) },
        text = { Text(androidx.compose.ui.res.stringResource(R.string.news_reply_to_site, link.sourceName.orEmpty(), channelName)) },
        dismissButton = { TextButton({ confirmation = false }) { Text(localized("Cancel")) } },
        confirmButton = { TextButton({
            confirmation = false
            sending = true
            failed = false
            val body = JSONObject().put("generation", link.generation)
                .put("thread", JSONObject().put("value", current.target.thread))
                .put("url", current.target.url).put("source_name", link.sourceName)
                .put("text", reply.trim()).put("consent_version", "website-server-thread-reply-1")
            quote?.takeIf { it.id in current.quoteIds.orEmpty() }?.let { body.put("quote", JSONObject().put("value", it.id)) }
            scope.launch {
                try {
                    when (client.newsWebsiteReply(link.id, body).getString("state")) {
                        "confirmed" -> { reply = ""; quote = null; reload++ }
                        "not_sent" -> failed = true
                        else -> recheck = true
                    }
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { recheck = true }
                finally { sending = false }
            }
        }) { Text(localized("Reply")) } },
    )
}

@Composable
private fun XenForoReplyRow(post: XenForoPost, showQuote: Boolean, quote: () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(post.byline, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
        Text(post.body, style = MaterialTheme.typography.bodyLarge)
        if (showQuote) TextButton(quote) { Text(newsText(R.string.news_quote_reply)) }
        HorizontalDivider()
    }
}

@Composable
internal fun ConnectNewsWebsite(news: NewsPresentation, close: () -> Unit, added: () -> Unit) {
    val client = news.client(news.current) ?: return
    val scope = rememberCoroutineScope()
    var address by remember { mutableStateOf("") }
    var candidate by remember { mutableStateOf<Pair<String, String>?>(null) }
    var failure by remember { mutableStateOf(false) }
    var pending by remember { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = { if (!pending) close() },
        title = { Text("XenForo") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                val found = candidate
                if (found == null) OutlinedTextField(address, { address = it.take(4_096) },
                    label = { Text(newsText(R.string.news_website_address)) }, singleLine = true, enabled = !pending)
                else { Text(found.second, style = MaterialTheme.typography.titleMedium); Text(found.first) }
                Text(newsText(R.string.news_website_public_reading))
                if (failure) Text(newsText(R.string.news_load_error), color = MaterialTheme.colorScheme.error)
            }
        },
        dismissButton = { TextButton(close, enabled = !pending) { Text(localized("Cancel")) } },
        confirmButton = {
            Button(enabled = !pending && (candidate != null || address.isNotBlank()), onClick = {
                pending = true
                failure = false
                scope.launch {
                    try {
                        val found = candidate
                        if (found == null) {
                            val requested = address.trim().let { if ("://" in it) it else "https://$it" }
                            require(newsHttps(requested) != null)
                            val verified = client.newsWebsiteDiscover(requested)
                            require(verified.getString("state") == "ready")
                            val base = verified.getString("base_url")
                            require(newsHttps(base) != null)
                            candidate = base to verified.getString("name")
                        } else {
                            requireNotNull(decodeXenForoLink(client.newsWebsiteAdd(found.first, found.second)))
                            added()
                            close()
                        }
                    } catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { failure = true }
                    finally { pending = false }
                }
            }) { Text(if (candidate == null) localized("Continue") else localized("Add")) }
        },
    )
}
