package com.basstok.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.validMemberIdentity
import com.basstok.app.model.PhotoCredit
import com.basstok.app.model.photoCredit
import com.basstok.app.model.ContentSummary
import com.basstok.app.model.SystemLabel
import com.basstok.app.model.contentSummary
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import org.json.JSONObject

internal const val OfficialNewsOrigin = "https://basstok.com"

internal sealed interface NewsSource {
    data class Current(val accountId: String) : NewsSource
    data class Saved(val accountId: String, val origin: String) : NewsSource
    data object Official : NewsSource
}

internal data class NewsChannel(val accountId: String, val name: String, val pictureId: String?)
internal data class NewsMedia(val id: String, val type: String, val photoCredit: PhotoCredit? = null)
internal data class NewsStory(val summary: ContentSummary, val media: NewsMedia?)
internal data class NewsPage(
    val channel: NewsChannel,
    val stories: List<NewsStory>,
    val nextOffset: Long?,
    // The normal first response is the only window eligible for nearby hints.
    // Explicit continuation never adds candidates to that window.
    val initialStoryIds: Set<String> = stories.map { it.summary.id }.toSet(),
)
internal data class NewsFeed(
    val page: NewsPage? = null,
    val loading: Boolean = false,
    val failed: Boolean = false,
)

// Only an authorized point result supplies authored context.
internal data class NewsTopicOverview(val body: String, val updatedAt: String,
    val mediaLinks: List<com.basstok.app.model.NewsMediaLink>)

internal fun decodeNewsTopic(value: JSONObject, id: String): NewsTopicOverview? {
    require(value.getString("id") == id)
    val overview = value.optJSONObject("overview") ?: return null
    val body = overview.getString("body")
    val updated = overview.getString("updated_at")
    require(body.toByteArray(Charsets.UTF_8).size in 1..16384)
    require(runCatching { java.time.Instant.parse(updated) }.isSuccess)
    return NewsTopicOverview(body, updated, com.basstok.app.model.newsMediaLinks(value))
}

internal fun JSONObject.requireNewsOwner(accountId: String, memberId: String? = null) {
    val owner = getJSONObject("owner")
    val actualMember = owner.getString("member_id")
    require(owner.getString("account_id") == accountId && validMemberIdentity(actualMember))
    require(memberId == null || actualMember == memberId)
}

private fun newsItems(value: JSONObject): List<NewsStory> {
    val items = value.getJSONArray("items")
    require(items.length() <= 20)
    val stories = List(items.length()) { index ->
        val item = items.getJSONObject(index)
        val media = item.optJSONObject("lead_media")?.let {
            val reference = it.getJSONObject("asset").getString("id")
            val type = it.getString("media_type")
            require(reference.isNotBlank() && reference != "index" && reference.length <= 256)
            require(type.length <= 256 && type.matches(Regex("(image|video)/[!-~]+")) && type.count { ch -> ch == '/' } == 1)
            NewsMedia(reference, type, photoCredit(it))
        }
        NewsStory(contentSummary(item), media)
    }
    require(stories.distinctBy { it.summary.id }.size == stories.size)
    return stories
}

private fun JSONObject.newsContinuation(offset: Long): Long? =
    if (isNull("next_offset")) null else getLong("next_offset").also { require(it > offset) }

internal fun decodeToday(value: JSONObject, accountId: String, memberId: String?, offset: Long): NewsPage {
    value.requireNewsOwner(accountId, memberId)
    val identity = value.getJSONObject("channel")
    val name = identity.getString("name")
    val picture = identity.optJSONObject("picture")?.getString("id")
    require(identity.getString("account_id") == accountId && name.isNotBlank() && name.toByteArray().size <= 256)
    require(picture == null || picture.matches(Regex("[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}")))
    return NewsPage(NewsChannel(accountId, name, picture), newsItems(value), value.newsContinuation(offset))
}

internal fun decodeOfficialStories(value: JSONObject, accountId: String, offset: Long): NewsPage {
    val items = newsItems(value)
    require(items.all { story -> story.summary.systemLabels.all { it == SystemLabel.Featured || it == SystemLabel.RepliesPaused } &&
        SystemLabel.Featured in story.summary.systemLabels })
    return NewsPage(NewsChannel(accountId, "Basstok Inc.", null), items, value.newsContinuation(offset))
}

internal fun <T> interleaveNews(rows: List<List<T>>): List<T> = buildList {
    repeat(rows.maxOfOrNull { it.size } ?: 0) { row ->
        rows.forEach { source -> source.getOrNull(row)?.let(::add) }
    }
}

internal fun Throwable.newsAccessClosed(): Boolean = this is ApiFailure && status in setOf(401, 403, 404, 410)

// The shell owns one bounded transient
// reading presentation for its exact admitted principal. An individual source
// client remains bound to the credential captured for that source.
internal class NewsPresentation(
    val current: NewsSource.Current,
    val memberId: String?,
    private val currentClient: BasstokApi,
    private val savedClients: suspend () -> List<Pair<String, BasstokApi>>,
    private val official: BasstokApi,
) {
    private val clients = mutableMapOf<NewsSource, BasstokApi>(current to currentClient, NewsSource.Official to official)
    private val permits = Semaphore(4)
    val pictures = NewsPictures()
    val websites = XenForoNews(currentClient, current.accountId, memberId)
    private var membershipSources by mutableStateOf<List<NewsSource>>(listOf(current))
    val feeds = mutableStateMapOf<NewsSource, NewsFeed>()
    private var followRevision = 0L
    var officialFollowing by mutableStateOf<Boolean?>(null)
        private set
    var changingOfficialFollow by mutableStateOf(false)
        private set
    var aggregateLoaded by mutableStateOf(false)
        private set
    var aggregateLoading by mutableStateOf(false)
        private set
    var aggregateFailed by mutableStateOf(false)
        private set
    var aggregatePaging by mutableStateOf(false)
        private set

    suspend fun callingAccess(previous: CallingAccess?): CallingAccess? {
        try {
            val identity = currentClient.newsCallingEligibility()
            return when (identity.getString("type")) {
                "number", "per_call", "provider_controlled" -> CallingAccess.Ready
                "caller_id_choice" -> {
                    requireNotNull(com.basstok.app.model.sponsoredCallerId(identity))
                    CallingAccess.Sponsored
                }
                "unavailable" -> CallingAccess.Unavailable
                else -> previous
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            return if (failure is ApiFailure && failure.status == 403) CallingAccess.Community else previous
        }
    }

    val channels: List<NewsSource> get() = membershipSources
    val aggregateSources: List<NewsSource> get() =
        membershipSources + listOfNotNull(NewsSource.Official.takeIf { officialFollowing == true })
    val confirmedEmpty: Boolean get() = aggregateLoaded && !aggregateFailed && !websites.hasMore && websites.rows.isEmpty() && aggregateSources.all {
        val feed = feeds[it]
        if (it == NewsSource.Official && feed?.page == null) true
        else feed?.page?.let { page -> page.stories.isEmpty() && page.nextOffset == null } == true
    }

    fun client(source: NewsSource): BasstokApi? = clients[source]

    suspend fun refresh() {
        if (aggregateLoading) return
        aggregateLoading = true
        try {
            val saved = if (memberId == null) emptyList() else savedClients()
            val ids = saved.map { (id, client) -> NewsSource.Saved(id, client.baseUrl) to client }
            (membershipSources - ids.map { it.first }.toSet() - current).forEach(::retire)
            ids.forEach { (source, client) ->
                val previous = clients[source]
                if (previous != null && !previous.sameNewsAuthority(client)) retire(source)
                clients[source] = if (previous?.sameNewsAuthority(client) == true) previous else client
            }
            membershipSources = listOf(current) + ids.map { it.first }
            coroutineScope {
                val external = async { websites.refresh() }
                val preference = async { refreshOfficialPreference() }
                val native = membershipSources.map { source -> async { permits.withPermit { load(source) } } }
                if (preference.await() == true) load(NewsSource.Official)
                native.awaitAll()
                external.await()
            }
            aggregateFailed = false
            aggregateLoaded = true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            aggregateFailed = true
        } finally {
            aggregateLoading = false
        }
    }

    private suspend fun refreshOfficialPreference(): Boolean? {
        val member = memberId ?: return null
        val revision = followRevision
        if (changingOfficialFollow) return officialFollowing
        try {
            val following = currentClient.newsOfficialFollow().also {
                it.requireNewsOwner(current.accountId, member)
            }.getBoolean("following")
            if (revision == followRevision) officialFollowing = following
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (revision == followRevision && failure.newsAccessClosed()) officialFollowing = null
        }
        return officialFollowing
    }

    suspend fun setOfficialFollowing(following: Boolean): Boolean {
        val member = memberId ?: return false
        if (changingOfficialFollow) return false
        changingOfficialFollow = true
        followRevision++
        try {
            val saved = currentClient.newsOfficialFollow(following).also {
                it.requireNewsOwner(current.accountId, member)
            }.getBoolean("following")
            require(saved == following)
            officialFollowing = saved
            if (saved) load(NewsSource.Official)
            return true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure.newsAccessClosed()) officialFollowing = null
            return false
        } finally {
            changingOfficialFollow = false
        }
    }

    suspend fun more() {
        if (aggregatePaging || aggregateLoading) return
        aggregatePaging = true
        try {
            coroutineScope {
                val external = async { websites.more() }
                aggregateSources.filter { feeds[it]?.page?.nextOffset != null }.map { source ->
                    async { permits.withPermit { load(source, more = true) } }
                }.awaitAll()
                external.await()
            }
        } finally { aggregatePaging = false }
    }

    suspend fun topic(source: NewsSource, id: String, offset: Long): NewsPage {
        val channel = requireNotNull(feeds[source]?.page?.channel)
        val client = requireNotNull(clients[source])
        return decodeNewsChannelStories(client.newsChannelStories(id, offset), channel, offset)
    }

    suspend fun load(source: NewsSource, more: Boolean = false) {
        val client = clients[source] ?: return
        val before = feeds[source] ?: NewsFeed()
        if (before.loading) return
        val offset = if (more) before.page?.nextOffset ?: return else 0
        feeds[source] = before.copy(loading = true, failed = false)
        try {
            val received = when (source) {
                is NewsSource.Current -> if (memberId != null) {
                    decodeToday(client.newsToday(offset), source.accountId, memberId, offset)
                } else {
                    val channel = before.page?.channel
                        ?: NewsChannel(source.accountId, client.account(source.accountId).name, null)
                    decodeNewsChannelStories(client.newsChannelStories(null, offset), channel, offset)
                }
                is NewsSource.Saved -> decodeToday(client.newsToday(offset), source.accountId, null, offset)
                NewsSource.Official -> {
                    val account = official.newsOfficialContext()
                    val id = account.getString("account_id")
                    if (!validAccountIdentity(id) || account.getString("authentication_origin") != OfficialNewsOrigin) {
                        pictures.retire(source)
                        feeds[source] = NewsFeed(loading = true)
                        throw IllegalArgumentException()
                    }
                    if (before.page?.channel?.accountId?.let { it != id } == true) {
                        pictures.retire(source)
                        feeds[source] = NewsFeed(loading = true)
                        if (more) throw IllegalStateException()
                    }
                    decodeOfficialStories(official.newsOfficialStories(offset), id, offset)
                }
            }
            if (source !in clients) return
            val merged = if (more) (before.page?.stories.orEmpty() + received.stories)
                .distinctBy { it.summary.id }.takeLast(300) else received.stories
            feeds[source] = NewsFeed(received.copy(stories = merged,
                initialStoryIds = if (more) before.page?.initialStoryIds.orEmpty() else received.initialStoryIds))
        } catch (cancelled: CancellationException) {
            feeds[source]?.let { feeds[source] = it.copy(loading = false) }
            throw cancelled
        } catch (failure: Exception) {
            if (failure.newsAccessClosed() || feeds[source]?.page == null) {
                pictures.retire(source)
                feeds[source] = NewsFeed(failed = true)
            } else feeds[source] = before.copy(failed = true)
        }
    }

    private fun retire(source: NewsSource) {
        feeds.remove(source)
        clients.remove(source)
        pictures.retire(source)
    }
}

internal fun decodeNewsChannelStories(value: JSONObject, channel: NewsChannel, offset: Long) =
    NewsPage(channel, newsItems(value), value.newsContinuation(offset))

internal enum class CallingAccess { Ready, Sponsored, Unavailable, Community }

internal fun newOfficialNewsClient() =
    BasstokApi(OfficialNewsOrigin, connectTimeoutMillis = 5_000, readTimeoutMillis = 8_000)
