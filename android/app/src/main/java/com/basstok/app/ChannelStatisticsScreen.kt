package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.LifecycleStartEffect
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import java.text.NumberFormat
import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

// Pending founders may read other
// administration, but not traffic. The API always checks current human authority.
internal fun AppState.canReadChannelStatistics(): Boolean =
    signedIn && accountSafety?.let { it.canReadAdministration && !it.pendingInitialFounder } == true

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChannelStatisticsScreen(
    model: BasstokViewModel, owner: MemberIdentity, fence: PresentationAuthorityFence,
    close: () -> Unit, accessClosed: () -> Unit,
) {
    var data by remember(owner, fence) { mutableStateOf<ChannelStatistics?>(null) }
    var loading by remember(owner, fence) { mutableStateOf(true) }
    var failed by remember(owner, fence) { mutableStateOf(false) }
    var denied by remember(owner, fence) { mutableStateOf(false) }
    var revision by remember(owner, fence) { mutableIntStateOf(0) }
    // This observer exists only while the authorized destination is open.
    LifecycleStartEffect(owner, fence) {
        revision++
        onStopOrDispose { }
    }
    LaunchedEffect(owner, fence, revision) {
        if (revision == 0 || denied) return@LaunchedEffect
        loading = true
        failed = false
        try {
            data = model.channelStatistics(owner, fence)
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (failure.newsAccessClosed()) {
                data = null
                denied = true
                accessClosed()
            } else failed = true
        } finally { loading = false }
    }

    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(topBar = {
            TopAppBar(title = { Text(localized("Statistics")) }, navigationIcon = {
                IconButton(close, modifier = Modifier.testTag("channel-statistics-back")) {
                    Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                }
            }, actions = {
                if (!denied) IconButton({ revision++ }, enabled = !loading,
                    modifier = Modifier.testTag("channel-statistics-refresh")) {
                    Icon(painterResource(R.drawable.ms_refresh), localized("Refresh"))
                }
            })
        }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
                Column(Modifier.widthIn(max = 720.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                    .padding(20.dp).testTag("channel-statistics"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    if (loading) LinearProgressIndicator(Modifier.fillMaxWidth())
                    if (denied) Text(localized("You no longer have access to this."),
                        modifier = Modifier.testTag("channel-statistics-denied"), color = MaterialTheme.colorScheme.error)
                    else {
                        if (failed) {
                            Text(localized(if (data == null) "Couldn’t load this page" else "Couldn’t refresh this page. Try again."),
                                color = MaterialTheme.colorScheme.error)
                            TextButton({ revision++ }, modifier = Modifier.testTag("channel-statistics-retry")) {
                                Text(localized("Retry"))
                            }
                        }
                        data?.let { StatisticsContent(it) }
                    }
                }
            }
        }
    }
}

@Composable
private fun StatisticsContent(data: ChannelStatistics) {
    var todayOnly by remember { mutableStateOf(false) }
    val number = NumberFormat.getIntegerInstance(AppLocalization.presentationLocale)
    val decimal = NumberFormat.getNumberInstance(AppLocalization.presentationLocale).apply { maximumFractionDigits = 1 }
    fun count(value: Long?) = value?.let { number.format(it) }
    fun mib(value: Long) = decimal.format(value.toDouble() / (1024 * 1024))
    val today = data.today()
    val period = if (todayOnly) today?.counts else data.totals.takeIf { data.days.isNotEmpty() }

    StatisticsNote("Last 7 days (UTC). Page views cover public Home, Topic and Story pages read without signing in. Requests include other traffic to this Channel.")
    if (!data.historyLoaded) StatisticsNote("Saved statistics are not available yet. Only recorded live traffic is shown.",
        Modifier.testTag("channel-statistics-partial"))

    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
        SegmentedButton(selected = !todayOnly, onClick = { todayOnly = false },
            shape = SegmentedButtonDefaults.itemShape(index = 0, count = 2),
            modifier = Modifier.testTag("statistics-seven-days")) {
            Text(localized("Recent days (UTC)"))
        }
        SegmentedButton(selected = todayOnly, onClick = { todayOnly = true },
            shape = SegmentedButtonDefaults.itemShape(index = 1, count = 2),
            modifier = Modifier.testTag("statistics-today")) {
            Text(localized("Today"))
        }
    }
    if (period == null) {
        Text(localized("No traffic statistics recorded yet."))
        return
    }
    val details = period.details
    val visits = details?.visits
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(localized("Public page views"), color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text(number.format(period.pageviews), style = MaterialTheme.typography.headlineLarge,
                modifier = Modifier.testTag("statistics-pageviews"))
            if (todayOnly) StatisticsMetric("Estimated unique visitors today", count(today?.estimatedVisitors),
                Modifier.testTag("statistics-today-visitors"))
            StatisticsMetric("Estimated visits", count(visits?.estimatedVisits), Modifier.testTag("statistics-visits"))
            StatisticsMetric("Visits with 2+ page views", count(visits?.engagedVisits))
            StatisticsMetric("Page views per estimated visit", visits?.takeIf { it.estimatedVisits > 0 }
                ?.let { decimal.format(it.measuredPageviews.toDouble() / it.estimatedVisits) })
            StatisticsMetric("Requests", count(period.requests))
        }
    }
    StatisticsNote("Daily visitors are approximate, based on likely browsers without cookies. People sharing a device or connection may count together. The same visitor may count again after a restart. Daily estimates cannot be combined into a unique weekly total.")
    if (visits != null) StatisticsNote("Visits are estimates from a temporary browser signal. Thirty minutes without a measured page starts a new visit. Eviction or restart can split visits. Two observed page views indicate engagement, not time spent.")
    if (details == null) StatisticsNote("Detailed statistics will appear as new traffic is recorded.",
        Modifier.testTag("statistics-no-details"))
    else if (details.classifiedRequests != period.requests || visits?.measuredPageviews != period.browsers[0]) {
        StatisticsMetric("Classified requests", "${number.format(details.classifiedRequests)} / ${number.format(period.requests)}")
        StatisticsMetric("Measured browser page views", "${number.format(details.visits.measuredPageviews)} / ${number.format(period.browsers[0])}")
        StatisticsNote("Older saved totals may not include detailed traffic or visit estimates.")
    }

    if (!todayOnly) StatisticsDisclosure("Recent days (UTC)", "statistics-daily") {
        val formatter = DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(AppLocalization.presentationLocale)
        data.days.forEach { day ->
            Text(formatter.format(LocalDate.ofEpochDay(day.day)), style = MaterialTheme.typography.titleSmall)
            StatisticsMetric("Public page views", count(day.counts.pageviews))
            StatisticsMetric("Estimated unique visitors", count(day.estimatedVisitors))
            StatisticsMetric("Estimated visits", count(day.counts.details?.visits?.estimatedVisits))
            StatisticsMetric("Requests", count(day.counts.requests))
            HorizontalDivider()
        }
    }
    StatisticsDisclosure("Most requested public paths", "statistics-paths") {
        StatisticsPaths(period.paths, number, "No public page views recorded yet.",
            "Approximate views by public page path, without query parameters.")
    }
    if (visits != null) {
        StatisticsDisclosure("Top entry pages", "statistics-entries") {
            StatisticsPaths(visits.entryPaths, number, "No measured entry paths yet.",
                "Approximate first measured pages of visits, without query parameters.")
        }
        StatisticsDisclosure("Entry sources", "statistics-sources") {
            referralLabels.zip(visits.entryReferrals).forEach { (label, value) -> StatisticsMetric(label, count(value)) }
        }
    }
    StatisticsDisclosure("Browser referrals", "statistics-referrals") {
        StatisticsMetric("Likely browser views", count(period.browsers[0]))
        StatisticsMetric("Known automated views", count(period.browsers[1]))
        StatisticsMetric("Other or unknown views", count(period.browsers[2]))
        referralLabels.zip(period.referrals).forEach { (label, value) -> StatisticsMetric(label, count(value)) }
    }
    StatisticsDisclosure("Browser devices", "statistics-devices") {
        listOf("Desktop", "Phone", "Tablet", "Unknown").zip(period.devices).forEach { (label, value) ->
            StatisticsMetric(label, count(value))
        }
    }
    StatisticsDisclosure("Requests by client", "statistics-clients") {
        val clients = details?.clients
        if (clients == null) Text(localized("Not available"), Modifier.testTag("statistics-clients-unavailable"),
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        else {
            StatisticsNote("Client classification is approximate and older traffic may not be classified.")
            StatisticsMetric("Classified requests", "${number.format(clients.sumOf { it.requests })} / ${number.format(period.requests)}")
            listOf("Apple", "Android", localized("Other")).zip(clients).forEachIndexed { index, (label, client) ->
                Column(Modifier.fillMaxWidth().testTag("statistics-client-$index"),
                    verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp),
                        verticalAlignment = Alignment.Top) {
                        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                        Text("${localized("Requests")}: ${number.format(client.requests)}",
                            style = MaterialTheme.typography.titleSmall, textAlign = TextAlign.End, modifier = Modifier.weight(1f))
                    }
                    Text("${localized("Responses")}: ${number.format(client.responses)} · ${localized("Outgoing MiB")}: ${mib(client.bodyBytes)}",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text("${localized("Client errors (4xx)")}: ${number.format(client.clientErrors)} · ${localized("Server errors (5xx)")}: ${number.format(client.serverErrors)}",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (index < clients.lastIndex) HorizontalDivider()
            }
        }
    }
    StatisticsDisclosure("Resource traffic", "statistics-resources") {
        StatisticsMetric("Responses", count(period.responses))
        StatisticsMetric("Client errors (4xx)", count(period.clientErrors))
        StatisticsMetric("Server errors (5xx)", count(period.serverErrors))
        StatisticsMetric("Incomplete requests", count(period.incomplete))
        StatisticsMetric("Outgoing MiB", mib(period.bodyBytes))
        StatisticsMetric("404 responses", count(details?.notFound))
        StatisticsMetric("AI crawler requests blocked", count(details?.aiBlocked))
        if (details != null) {
            val share = details.classifiedRequests.takeIf { it > 0 }?.let {
                NumberFormat.getPercentInstance(AppLocalization.presentationLocale).apply { maximumFractionDigits = 1 }
                    .format(details.notFound.toDouble() / it)
            }
            StatisticsMetric("404 share", share)
            StatisticsNote("404 shares use classified requests, not older unclassified totals.")
            StatisticsDisclosure("Why requests returned 404", "statistics-404") {
                listOf("Unresolved public route", "Matched target unavailable", "Asset unavailable", "Static file missing",
                    "API or event target unavailable", "Other 404").zip(details.notFoundCauses).forEach { (label, value) ->
                    StatisticsMetric(label, count(value))
                }
            }
            resourceLabels.zip(details.resources).filter { it.second.requests > 0 }.forEach { (label, resource) ->
                StatisticsDisclosure(label) {
                    StatisticsMetric("Requests", count(resource.requests))
                    StatisticsMetric("Responses", count(resource.responses))
                    StatisticsMetric("Successful (2xx)", count(resource.successful))
                    StatisticsMetric("Redirects (3xx)", count(resource.redirects))
                    StatisticsMetric("Client errors (4xx)", count(resource.clientErrors))
                    StatisticsMetric("Server errors (5xx)", count(resource.serverErrors))
                    StatisticsMetric("Other status", count(resource.otherStatus))
                    StatisticsMetric("404 responses", count(resource.notFound))
                    StatisticsMetric("Incomplete requests", count(resource.incomplete))
                    StatisticsMetric("AI blocks", count(resource.aiBlocked))
                    StatisticsMetric("Outgoing MiB", mib(resource.bodyBytes))
                }
            }
        }
    }
    StatisticsNote("Browser and bot classification is best effort. Traffic counts include yielded response body bytes after compression, not network headers. Statistics may be incomplete and are not for billing or auditing.")
}

private val referralLabels = listOf("No referrer", "Same site", "Search engine", "Social media", "Other website")
private val resourceLabels = listOf("Home", "Topics", "Stories and replies", "Assets", "Static files", "API",
    "Event streams", "Authentication", "System", "Other web")

@Composable
private fun StatisticsMetric(label: String, value: String?, modifier: Modifier = Modifier) {
    Row(modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.Top) {
        Text(localized(label), Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
        Text(value ?: localized("Not available"), Modifier.weight(0.65f), textAlign = TextAlign.End,
            style = MaterialTheme.typography.titleSmall,
            color = if (value == null) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface)
    }
}

@Composable
private fun StatisticsNote(key: String, modifier: Modifier = Modifier) {
    Text(localized(key), modifier, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
}

@Composable
private fun StatisticsDisclosure(label: String, tag: String? = null, content: @Composable ColumnScope.() -> Unit) {
    var open by remember(label) { mutableStateOf(false) }
    HorizontalDivider()
    TextButton({ open = !open }, modifier = Modifier.fillMaxWidth().then(
        if (tag == null) Modifier else Modifier.testTag(tag))) {
        Text(localized(label), Modifier.weight(1f).semantics { heading() }, textAlign = TextAlign.Start)
        Icon(if (open) painterResource(R.drawable.ms_keyboard_arrow_up) else painterResource(R.drawable.ms_keyboard_arrow_down), null)
    }
    if (open) Column(Modifier.fillMaxWidth().padding(start = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp), content = content)
}

@Composable
private fun StatisticsPaths(paths: List<TrafficPath>, number: NumberFormat, empty: String, description: String) {
    if (paths.isEmpty()) StatisticsNote(empty)
    else {
        StatisticsNote(description)
        for (path in paths) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            // Already-authorized public path text only; no web navigation or request.
            Text(path.path, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
            Text(number.format(path.views), style = MaterialTheme.typography.titleSmall)
        }
    }
}
