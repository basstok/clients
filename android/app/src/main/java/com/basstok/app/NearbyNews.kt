package com.basstok.app

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.os.CancellationSignal
import android.os.SystemClock
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.core.content.ContextCompat
import androidx.core.location.LocationManagerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.basstok.app.model.Label
import com.basstok.app.model.SystemLabel
import com.basstok.app.model.TopicLocation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume
import kotlin.math.*


internal data class NearbyNewsOwner(val origin: String, val accountId: String, val memberId: String?)

// A private, transient device estimate. It has no JSON or persistence surface
// (and deliberately no generated toString() showing the coordinates).
internal class NearbyNewsFix private constructor(
    private val latitude: Double, private val longitude: Double, private val elapsedNanos: Long,
) {
    fun remainingMillis(nowNanos: Long): Long = if (nowNanos < elapsedNanos) 0 else
        ((MAX_AGE_NANOS - (nowNanos - elapsedNanos)) / 1_000_000L).coerceAtLeast(0L)

    fun distanceKm(point: TopicLocation): Double {
        val a = Math.toRadians(latitude)
        val b = Math.toRadians(point.latitude)
        val dLat = b - a
        val dLon = Math.toRadians(point.longitude - longitude)
        val haversine = sin(dLat / 2).pow(2) + cos(a) * cos(b) * sin(dLon / 2).pow(2)
        return 2 * 6371.0 * asin(sqrt(haversine.coerceIn(0.0, 1.0)))
    }

    companion object {
        private const val MAX_AGE_NANOS = 120_000_000_000L
        internal fun fromReading(latitude: Double, longitude: Double, accuracyMeters: Float,
            elapsedNanos: Long, nowNanos: Long): NearbyNewsFix? {
            if (!latitude.isFinite() || latitude !in -90.0..90.0 ||
                !longitude.isFinite() || longitude !in -180.0..180.0 ||
                !accuracyMeters.isFinite() || accuracyMeters <= 0f || accuracyMeters > 25_000f ||
                elapsedNanos <= 0 || nowNanos < elapsedNanos || nowNanos - elapsedNanos >= MAX_AGE_NANOS) return null
            return NearbyNewsFix(latitude, longitude, elapsedNanos)
        }
    }
}

private fun locatedTopics(labels: List<Label>): Map<String, TopicLocation> =
    labels.groupBy(Label::id).mapNotNull { (id, matches) ->
        matches.singleOrNull()?.location?.let { id to it }
    }.toMap()

private fun nearbySlots(page: NewsPage): List<Int> = page.stories.indices.filter { index ->
    val summary = page.stories[index].summary
    index >= 2 && summary.id in page.initialStoryIds && summary.systemLabels.none {
        it == SystemLabel.Featured || it == SystemLabel.Hidden || it == SystemLabel.NeedsReview
    }
}

internal fun hasNearbyNewsMetadata(page: NewsPage?, topicAccountId: String, labels: List<Label>): Boolean {
    if (page == null || page.channel.accountId != topicAccountId) return false
    val points = locatedTopics(labels)
    return nearbySlots(page).any { index -> page.stories[index].summary.labels.any { it.id in points } }
}

// Promote at most two nearby ordinary Stories within the original authorized
// window. Keep leading/Featured rows and later pages fixed; every other row
// retains its relative order. Caller applies this only to the matching Account.
internal fun nearbyNewsOrder(page: NewsPage, topicAccountId: String, labels: List<Label>,
    fix: NearbyNewsFix?): List<NewsStory> {
    if (fix == null || page.channel.accountId != topicAccountId) return page.stories
    val points = locatedTopics(labels)
    val slots = nearbySlots(page)
    val promote = slots.mapNotNull { index ->
        val distance = page.stories[index].summary.labels.mapNotNull { points[it.id]?.let(fix::distanceKm) }.minOrNull()
        if (distance != null && distance <= 75.0) index to distance else null
    }.sortedWith(compareBy<Pair<Int, Double>> { it.second }.thenBy { it.first }).take(2).map { it.first }
    if (promote.isEmpty()) return page.stories
    val selected = promote.toSet()
    val order = promote + slots.filterNot(selected::contains)
    if (order == slots) return page.stories
    return page.stories.toMutableList().apply {
        slots.zip(order).forEach { (destination, original) -> this[destination] = page.stories[original] }
    }
}

private fun hasCoarseLocation(context: Context) = ContextCompat.checkSelfPermission(context,
    Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED

// The linked AndroidX compatibility helper uses the platform LocationManager,
// with one cancellable current fix on both current and older supported Android.
@SuppressLint("MissingPermission")
internal suspend fun readNearbyNewsFix(context: Context): NearbyNewsFix? {
    if (!hasCoarseLocation(context)) return null
    val manager = context.getSystemService(LocationManager::class.java) ?: return null
    try {
        val enabled = manager.getProviders(true)
        val provider = listOf(LocationManager.FUSED_PROVIDER, LocationManager.NETWORK_PROVIDER)
            .firstOrNull { it in enabled } ?: return null
        val location = withTimeoutOrNull(12_000) {
            suspendCancellableCoroutine<Location?> { continuation ->
                val signal = CancellationSignal()
                continuation.invokeOnCancellation { signal.cancel() }
                try {
                    LocationManagerCompat.getCurrentLocation(manager, provider, signal,
                        ContextCompat.getMainExecutor(context)) { result ->
                        if (continuation.isActive) continuation.resume(result)
                    }
                } catch (_: SecurityException) {
                    if (continuation.isActive) continuation.resume(null)
                } catch (_: IllegalArgumentException) {
                    if (continuation.isActive) continuation.resume(null)
                }
            }
        } ?: return null
        if (!hasCoarseLocation(context) || !location.hasAccuracy()) return null
        return NearbyNewsFix.fromReading(location.latitude, location.longitude, location.accuracy,
            location.elapsedRealtimeNanos, SystemClock.elapsedRealtimeNanos())
    } catch (cancelled: CancellationException) { throw cancelled }
    catch (_: Exception) { return null }
}

internal class NearbyNewsControl(val enabled: Boolean, val fix: NearbyNewsFix?, val permissionPending: Boolean,
    val toggle: () -> Unit)

@Composable
internal fun rememberNearbyNews(model: BasstokViewModel, owner: NearbyNewsOwner?, fence: PresentationAuthorityFence,
    active: Boolean, hasMetadata: Boolean, readLocation: suspend (Context) -> NearbyNewsFix?): NearbyNewsControl = key(model, owner, fence) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var enabled by remember { mutableStateOf(owner?.let { model.nearbyNewsEnabled(it, fence) } == true) }
    var pending by remember { mutableStateOf(false) }
    var fix by remember { mutableStateOf<NearbyNewsFix?>(null) }
    val inFlight = remember { mutableStateOf<Job?>(null) }
    var foreground by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) }
    var foregroundRevision by remember(lifecycle) { mutableIntStateOf(0) }
    val activeNow by rememberUpdatedState(active)
    val reader by rememberUpdatedState(readLocation)
    val coarseGranted = hasCoarseLocation(context)

    fun current() = owner != null && model.acceptsNearbyNewsOwner(owner, fence)
    fun discardFix() { inFlight.value?.cancel(); inFlight.value = null; fix = null }
    fun choose(value: Boolean) {
        if (!value) { enabled = false; discardFix() }
        val saved = owner != null && current() && runCatching {
            model.setNearbyNewsEnabled(owner, fence, value)
        }.getOrDefault(false)
        if (value) enabled = saved
    }

    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (pending) {
            pending = false
            if (activeNow && current()) choose(granted && hasCoarseLocation(context))
        }
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> if (!foreground) { foreground = true; foregroundRevision++ }
                Lifecycle.Event.ON_PAUSE, Lifecycle.Event.ON_STOP -> { foreground = false; discardFix() }
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); discardFix() }
    }
    LaunchedEffect(active) { if (!active) { pending = false; discardFix() } }
    LaunchedEffect(active, foreground, foregroundRevision, enabled, hasMetadata, coarseGranted) {
        fix = null
        if (!active || !foreground || !enabled || !current()) return@LaunchedEffect
        // A saved opt-in never triggers a permission request. Revocation returns
        // to ordinary News until a new deliberate action.
        if (!hasCoarseLocation(context)) { choose(false); return@LaunchedEffect }
        if (!hasMetadata) return@LaunchedEffect
        val job = currentCoroutineContext()[Job]
        inFlight.value = job
        try {
            val received = try { reader(context) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
            currentCoroutineContext().ensureActive()
            if (!activeNow || !foreground || !enabled || !current()) return@LaunchedEffect
            if (!hasCoarseLocation(context)) { choose(false); return@LaunchedEffect }
            val remaining = received?.remainingMillis(SystemClock.elapsedRealtimeNanos()) ?: 0L
            if (remaining > 0) {
                fix = received
                delay(remaining)
                fix = null
            }
        } finally { if (inFlight.value === job) inFlight.value = null }
    }
    NearbyNewsControl(enabled, fix?.takeIf { active && foreground && enabled && hasMetadata && current() &&
        hasCoarseLocation(context) && it.remainingMillis(SystemClock.elapsedRealtimeNanos()) > 0 }, pending) {
        if (activeNow && current() && !pending) {
            if (enabled) choose(false)
            else if (hasCoarseLocation(context)) choose(true)
            else {
                // This is the only system permission request, from the exact
                // reader's menu action. Other granted permissions are not consent.
                pending = true
                try { permission.launch(Manifest.permission.ACCESS_COARSE_LOCATION) }
                catch (_: Exception) { pending = false; choose(false) }
            }
        }
    }
}

@Composable
internal fun NearbyNewsMenu(control: NearbyNewsControl) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton({ open = true }, modifier = Modifier.testTag("news-discovery-menu")) {
            Icon(painterResource(R.drawable.ms_more_vert), localized("More options"))
        }
        DropdownMenu(open, { open = false }) {
            DropdownMenuItem(text = {
                Column {
                    Text(localized("Nearby news"))
                    Text(localized("Uses approximate location on this device only."),
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }, trailingIcon = { if (control.enabled) Icon(painterResource(R.drawable.ms_check), null) },
                enabled = !control.permissionPending,
                modifier = Modifier.testTag("news-nearby-toggle").semantics { selected = control.enabled },
                onClick = { open = false; control.toggle() })
        }
    }
}
