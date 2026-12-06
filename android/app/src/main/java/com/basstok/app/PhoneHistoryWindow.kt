package com.basstok.app

import androidx.compose.runtime.*
import com.basstok.app.model.*
import java.time.Instant
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock


internal enum class PhoneHistorySource { Calls, Texts, Faxes;
    val service: PrivatePhoneHistory? get() = when (this) {
        Calls -> null
        Texts -> PrivatePhoneHistory.Texts
        Faxes -> PrivatePhoneHistory.Faxes
    }
}
internal fun PrivatePhoneHistory.source() = if (this == PrivatePhoneHistory.Texts) PhoneHistorySource.Texts else PhoneHistorySource.Faxes

internal enum class PhoneHistoryFilter(val title: String, val emptyMessage: String, val sources: List<PhoneHistorySource>) {
    Recents("Recents", "No recent activity", PhoneHistorySource.entries),
    Missed("Missed calls", "No missed calls", listOf(PhoneHistorySource.Calls)),
    Fax("Fax", "No faxes yet", listOf(PhoneHistorySource.Faxes)),
    Texts("Text messages (SMS)", "No SMS yet", listOf(PhoneHistorySource.Texts));

    val service get() = sources.singleOrNull()?.service
}

internal sealed interface PhoneActivityRow {
    val key: String
    val time: Instant
    val peerNumber: String?
    fun matches(query: String): Boolean
    data class Call(val value: RecentCommunicationCall) : PhoneActivityRow {
        override val key get() = when (value) {
            is RecentCommunicationCall.Telephone -> "call-phone/${value.id}"
            is RecentCommunicationCall.Basstok -> "call-basstok/${value.ownerAccountId}/${value.id}"
        }
        override val time get() = value.createdAt
        override val peerNumber get() = (value as? RecentCommunicationCall.Telephone)?.phoneNumber
        override fun matches(query: String) = when (value) {
            is RecentCommunicationCall.Telephone -> value.number.contains(query, ignoreCase = true)
            is RecentCommunicationCall.Basstok -> value.connectedPeople.any { it.contains(query, ignoreCase = true) }
        }
    }
    data class Service(val value: PrivatePhoneReceipt) : PhoneActivityRow {
        override val key get() = "${value.kind.wire}-${value.id}"
        override val time get() = value.createdAt
        override val peerNumber get() = value.identity
        override fun matches(query: String) = value.identity.contains(query, ignoreCase = true) ||
            (value is PrivatePhoneReceipt.Text && value.sms.text.contains(query, ignoreCase = true))
    }
}

// One disposable owner-scoped window over three independent ordinary pages.
// A source can fail, be empty with a continuation, or refresh independently.
// No combined server cursor or persistent copy of recipient history.
internal class PhoneHistoryWindow(private val readLease: Mutex = Mutex()) {
    private enum class FailedPage { Newest, Earlier }
    // The private SMS and fax collections share the same current Member
    // operation lease on the server. Serialize every history batch, including
    // a refresh racing a deliberate retry or continuation.
    private var pendingReads by mutableIntStateOf(0)
    val reading: Boolean get() = pendingReads != 0
    suspend fun withReadLease(read: suspend () -> Unit) {
        // Mark the batch while it waits for a visible-contact/capability page
        // as well, so a repeated tap cannot enqueue additional history pages.
        pendingReads++
        try { readLease.withLock { read() } } finally { pendingReads-- }
    }
    var calls by mutableStateOf<RecentCommunicationCalls?>(null)
        private set
    var texts by mutableStateOf<PrivatePhoneReceipts?>(null)
        private set
    var faxes by mutableStateOf<PrivatePhoneReceipts?>(null)
        private set
    private var failures by mutableStateOf<Map<PhoneHistorySource, FailedPage>>(emptyMap())
    val failed: Set<PhoneHistorySource> get() = failures.keys
    fun retryAppend(source: PhoneHistorySource): Boolean? = failures[source]?.let { it == FailedPage.Earlier }
    var loading by mutableStateOf<Set<PhoneHistorySource>>(emptySet())
        private set
    private val epochs = mutableMapOf<PhoneHistorySource, Long>()

    fun service(kind: PrivatePhoneHistory) = if (kind == PrivatePhoneHistory.Texts) texts else faxes
    fun known(source: PhoneHistorySource) = if (source == PhoneHistorySource.Calls) calls != null else service(requireNotNull(source.service)) != null
    fun more(source: PhoneHistorySource) = if (source == PhoneHistorySource.Calls) calls?.cursor != null else service(requireNotNull(source.service))?.before != null
    fun exhausted(filter: PhoneHistoryFilter) = filter.sources.all { known(it) && it !in failed && !more(it) }
    fun hasActivity() = calls?.items?.isNotEmpty() == true || texts?.items?.isNotEmpty() == true || faxes?.items?.isNotEmpty() == true
    fun confirmedEmpty() = exhausted(PhoneHistoryFilter.Recents) && !hasActivity()

    fun rows(filter: PhoneHistoryFilter, query: String, knownName: (String) -> String? = { null }): List<PhoneActivityRow> = buildList<PhoneActivityRow> {
        if (PhoneHistorySource.Calls in filter.sources) calls?.items.orEmpty().forEach { call ->
            if (filter != PhoneHistoryFilter.Missed || call is RecentCommunicationCall.Telephone && call.isMissed)
                add(PhoneActivityRow.Call(call))
        }
        for (source in filter.sources) source.service?.let { kind ->
            service(kind)?.items.orEmpty().forEach { add(PhoneActivityRow.Service(it)) }
        }
    }.filter { row -> row.matches(query.trim()) ||
        row.peerNumber?.let(knownName)?.contains(query.trim(), ignoreCase = true) == true
    }.sortedWith(compareByDescending<PhoneActivityRow> { it.time }.thenBy { it.key })

    fun begin(source: PhoneHistorySource): Long {
        val epoch = (epochs[source] ?: 0) + 1
        epochs[source] = epoch
        loading = loading + source
        return epoch
    }
    fun accepts(source: PhoneHistorySource, epoch: Long) = epochs[source] == epoch
    fun finish(source: PhoneHistorySource, epoch: Long) {
        if (accepts(source, epoch)) loading = loading - source
    }
    fun acceptCalls(epoch: Long, fresh: RecentCommunicationCalls, append: Boolean) {
        if (!accepts(PhoneHistorySource.Calls, epoch)) return
        calls = if (!append) fresh else fresh.copy(items =
            (calls?.items.orEmpty() + fresh.items).distinctBy { PhoneActivityRow.Call(it).key }.takeLast(300))
        failures = failures - PhoneHistorySource.Calls
    }
    fun acceptService(kind: PrivatePhoneHistory, epoch: Long, fresh: PrivatePhoneReceipts, append: Boolean) {
        val source = kind.source()
        if (!accepts(source, epoch)) return
        require(fresh.items.all { it.kind == kind })
        val value = if (!append) fresh else fresh.copy(items =
            (service(kind)?.items.orEmpty() + fresh.items).distinctBy(PrivatePhoneReceipt::id).takeLast(180))
        if (kind == PrivatePhoneHistory.Texts) texts = value else faxes = value
        failures = failures - source
    }
    fun fail(source: PhoneHistorySource, epoch: Long, closed: Boolean, append: Boolean = false, quiet: Boolean = false) {
        if (!accepts(source, epoch)) return
        if (closed) clear(source)
        else if (quiet && known(source)) return
        // A failed continuation remains retryable at that same cursor;
        // restarting its head would drop the already accepted older rows.
        failures = failures + (source to if (append && !closed) FailedPage.Earlier else FailedPage.Newest)
    }
    fun invalidate(source: PhoneHistorySource) {
        // Retire any in-flight response for this definitively unavailable presentation.
        val epoch = begin(source)
        fail(source, epoch, closed = true)
        finish(source, epoch)
    }
    private fun clear(source: PhoneHistorySource) {
        when (source) {
            PhoneHistorySource.Calls -> calls = null
            PhoneHistorySource.Texts -> texts = null
            PhoneHistorySource.Faxes -> faxes = null
        }
    }
}
