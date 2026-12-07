package com.basstok.app

import com.basstok.app.api.boundedMemberSearchQueryInput
import com.basstok.app.api.validatedMemberSearchQuery
import com.basstok.app.api.ApiFailure
import com.basstok.app.model.DirectRecipientInput
import com.basstok.app.model.DirectRecipientMatch
import com.basstok.app.model.directRecipientInput
import com.basstok.app.model.Page
import com.basstok.app.model.Participant
import com.basstok.app.model.newMessageEmailAddress
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

internal enum class DirectRecipientProblem { Unknown, Unavailable, Ambiguous, Retry, EncryptedUnavailable, EncryptedRequiresAndroid12 }

private fun directRecipientProblem(failure: Exception): DirectRecipientProblem {
    val rejection = failure as? ApiFailure
    if (rejection?.code == "secure_chat_unavailable") return DirectRecipientProblem.EncryptedUnavailable
    if (rejection?.code == "secure_chat_requires_android_12") return DirectRecipientProblem.EncryptedRequiresAndroid12
    return when (rejection?.status) {
        404 -> DirectRecipientProblem.Unknown
        403 -> DirectRecipientProblem.Unavailable
        409 -> if (rejection?.code == "direct_recipient_changed") DirectRecipientProblem.Retry
            else DirectRecipientProblem.Ambiguous
        else -> DirectRecipientProblem.Retry
    }
}

internal fun isPhoneRecipientInput(query: String): Boolean =
    newMessageEmailAddress(query) == null && (pickedPhoneNumber(query) != null || query.trimStart().startsWith("+"))

internal data class ParticipantSearchState(
    val context: ParticipantSearchContext,
    val query: String = "",
    val participants: List<Participant> = emptyList(),
    val nextOffset: Long? = null,
    val loading: Boolean = false,
    val loadingMore: Boolean = false,
    val searched: Boolean = false,
    val queryTooLong: Boolean = false,
    val error: String? = null,
    val directMatch: DirectRecipientMatch? = null,
    val directProblem: DirectRecipientProblem? = null,
    val openingDirect: Boolean = false,
)

internal data class ParticipantSearchContext(
    val communityOrigin: String,
    val accountId: String?,
    val memberId: String?,
    val authorizationRevision: Long,
)

/**
 * Owns the bounded, disposable state for one New message participant search.
 * A generation fence remains authoritative even when a transport completes
 * after cancellation, so an old query can never replace a newer result.
 */
internal class ParticipantSearchController(
    private val scope: CoroutineScope,
    initialContext: ParticipantSearchContext,
    private val request: suspend (
        context: ParticipantSearchContext,
        query: String,
        offset: Long,
        limit: Int,
    ) -> Page<Participant>,
    private val directRequest: suspend (ParticipantSearchContext, DirectRecipientInput) -> DirectRecipientMatch,
    private val failureMessage: (Exception) -> String,
    private val debounceMillis: Long = 300L,
) {
    companion object {
        const val PageSize = 20
        const val MaximumResidentResults = 100
    }

    private var context = initialContext
    private val mutableState = MutableStateFlow(ParticipantSearchState(context))
    val state: StateFlow<ParticipantSearchState> = mutableState.asStateFlow()

    private var generation = 0L
    private var activeRequest: Job? = null

    init {
        require(debounceMillis >= 0)
    }

    fun reset() {
        ++generation
        activeRequest?.cancel()
        activeRequest = null
        mutableState.value = ParticipantSearchState(context)
    }

    fun updateContext(value: ParticipantSearchContext) {
        if (value == context) return
        context = value
        reset()
    }

    fun updateQuery(value: String) {
        val ticket = ++generation
        activeRequest?.cancel()
        activeRequest = null
        val admitted = boundedMemberSearchQueryInput(value)
        val query = admitted.normalizedQuery
        val direct = directRecipientInput(query)
        val external = direct == null && (newMessageEmailAddress(query) != null || isPhoneRecipientInput(query))
        mutableState.value = ParticipantSearchState(
            context = context,
            query = admitted.displayQuery,
            loading = query.isNotEmpty() && !external && !admitted.tooLong && context.memberId != null,
            queryTooLong = admitted.tooLong,
        )
        if (query.isEmpty() || external || admitted.tooLong || context.memberId == null) return
        val requestContext = context
        activeRequest = scope.launch {
            delay(debounceMillis)
            if (direct != null) loadDirect(ticket, requestContext, direct)
            else load(ticket, requestContext, query, offset = 0, append = false)
        }
    }

    fun loadMore() {
        val current = mutableState.value
        val offset = current.nextOffset ?: return
        if (current.loading || current.loadingMore || current.openingDirect || current.query.isEmpty() ||
            current.queryTooLong ||
            current.participants.size >= MaximumResidentResults) return
        val ticket = ++generation
        activeRequest?.cancel()
        mutableState.value = current.copy(loadingMore = true, error = null)
        val requestContext = context
        val query = validatedMemberSearchQuery(current.query)
        activeRequest = scope.launch {
            load(ticket, requestContext, query, offset, append = true)
        }
    }

    fun retry() {
        val current = mutableState.value
        if (current.loading || current.loadingMore || current.openingDirect || current.query.isEmpty() ||
            current.queryTooLong || context.memberId == null) return
        val direct = directRecipientInput(current.query)
        if (direct != null) {
            val ticket = ++generation
            activeRequest?.cancel()
            mutableState.value = current.copy(loading = true, directMatch = null, directProblem = null, error = null)
            val requestContext = context
            activeRequest = scope.launch { loadDirect(ticket, requestContext, direct) }
            return
        }
        if (newMessageEmailAddress(current.query) != null || isPhoneRecipientInput(current.query)) return
        val append = current.searched && current.nextOffset != null
        val offset = if (append) requireNotNull(current.nextOffset) else 0L
        val ticket = ++generation
        activeRequest?.cancel()
        mutableState.value = current.copy(
            loading = !append,
            loadingMore = append,
            error = null,
        )
        val requestContext = context
        val query = validatedMemberSearchQuery(current.query)
        activeRequest = scope.launch {
            load(ticket, requestContext, query, offset, append)
        }
    }

    fun beginDirectOpen(match: DirectRecipientMatch): Long? {
        val current = mutableState.value
        if (current.loading || current.openingDirect || current.directMatch != match) return null
        val ticket = ++generation
        mutableState.value = current.copy(openingDirect = true, directProblem = null)
        return ticket
    }

    fun acceptsDirectOpen(ticket: Long, match: DirectRecipientMatch): Boolean =
        ticket == generation && mutableState.value.openingDirect && mutableState.value.directMatch == match

    fun rejectDirectOpen(ticket: Long, match: DirectRecipientMatch, failure: Exception) {
        val current = mutableState.value
        if (!acceptsDirectOpen(ticket, match)) return
        // A conflict after an explicit exact match can be a changed binding,
        // not necessarily an ambiguous initial lookup. Never present that
        // previously displayed identity as actionable again without a read.
        mutableState.value = current.copy(openingDirect = false, directMatch = null,
            directProblem = directRecipientProblem(failure))
    }

    fun finishDirectOpen(ticket: Long, match: DirectRecipientMatch) {
        if (acceptsDirectOpen(ticket, match)) mutableState.value = mutableState.value.copy(openingDirect = false)
    }

    private suspend fun loadDirect(ticket: Long, requestContext: ParticipantSearchContext, input: DirectRecipientInput) {
        try {
            val result = directRequest(requestContext, input)
            if (ticket != generation || requestContext != context) return
            require(result.input == input)
            mutableState.value = mutableState.value.copy(loading = false, searched = true, directMatch = result)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (ticket == generation && requestContext == context) mutableState.value = mutableState.value.copy(
                loading = false, searched = true, directMatch = null, directProblem = directRecipientProblem(failure))
        } finally {
            if (ticket == generation) activeRequest = null
        }
    }

    private suspend fun load(
        ticket: Long,
        requestContext: ParticipantSearchContext,
        query: String,
        offset: Long,
        append: Boolean,
    ) {
        try {
            val page = request(requestContext, query, offset, PageSize)
            if (ticket != generation || requestContext != context) return
            val prior = if (append) mutableState.value.participants else emptyList()
            val participants = (prior + page.items)
                .distinctBy(Participant::id)
                .take(MaximumResidentResults)
            mutableState.value = mutableState.value.copy(
                participants = participants,
                nextOffset = page.nextOffset.takeIf {
                    participants.size < MaximumResidentResults
                },
                loading = false,
                loadingMore = false,
                searched = true,
                error = null,
            )
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (ticket != generation) return
            mutableState.value = mutableState.value.copy(
                loading = false,
                loadingMore = false,
                searched = true,
                error = failureMessage(failure),
            )
        } finally {
            if (ticket == generation) activeRequest = null
        }
    }
}
