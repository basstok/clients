package com.basstok.app

import com.basstok.app.api.validMemberIdentity
import com.basstok.app.model.Chat
import java.util.UUID
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

internal const val MaximumPendingChatCreates = 32
internal const val MaximumPendingChatCreateBytes = 256 * 1024
private const val MaximumChatParticipants = 32
private const val MaximumChatTitleBytes = 256

internal data class PendingChatCreateFence(
    val communityOrigin: String,
    val accountId: String,
    val memberId: String,
)

internal data class PendingChatCreate(
    val id: String,
    val fence: PendingChatCreateFence,
    val participantIds: List<String>,
    val title: String?,
) {
    fun belongsTo(candidate: PendingChatCreateFence?): Boolean = fence == candidate

    /**
     * A direct Chat create is idempotent by its exact Member pair, so a closed
     * existing direct Chat also closes the same saved pair. The saved ID is an
     * idempotency key rather than a proposed Chat identity.
     */
    fun matchesDefinitivelyClosedChat(
        participantIds: List<String>?,
    ): Boolean {
        if (this.participantIds.size != 2 || participantIds == null) return false
        val closedParticipants = participantIds.distinct().sorted()
        return closedParticipants.size == 2 &&
            this.participantIds == closedParticipants
    }
}

private data class CanonicalChatCreatePayload(
    val participantIds: List<String>,
    val title: String?,
)

internal fun validAccountIdentity(value: String): Boolean =
    value.isNotEmpty() && value.toByteArray(Charsets.UTF_8).size <= 128 &&
        value.all { character ->
            character in 'a'..'z' || character in 'A'..'Z' ||
                character in '0'..'9' || character == '-' ||
                character == '_' || character == '.'
        }

private fun validCanonicalUuid(value: String): Boolean =
    value.length == 36 && runCatching {
        UUID.fromString(value).toString() == value
    }.getOrDefault(false)



private fun canonicalChatCreatePayload(
    memberId: String,
    selectedParticipantIds: List<String>,
    title: String?,
): CanonicalChatCreatePayload {
    require(validMemberIdentity(memberId)) {
        localized("Chat creation requires a valid signed-in Member.")
    }
    val participants = (selectedParticipantIds + memberId).distinct().sorted()
    require(participants.size in 1..MaximumChatParticipants &&
        participants.all(::validMemberIdentity)) {
        localized("Choose up to 31 valid people, or message yourself.")
    }
    val canonicalTitle = if (participants.size != 2) {
        title?.trim()?.ifBlank { null }
    } else {
        null
    }
    require(canonicalTitle == null ||
        canonicalTitle.toByteArray(Charsets.UTF_8).size <= MaximumChatTitleBytes) {
        localized("Group name must be no more than 256 bytes.")
    }
    return CanonicalChatCreatePayload(participants, canonicalTitle)
}

private fun validPendingChatCreate(value: PendingChatCreate): Boolean =
    validCanonicalUuid(value.id) &&
        value.fence.communityOrigin.isNotEmpty() &&
        validAccountIdentity(value.fence.accountId) &&
        validMemberIdentity(value.fence.memberId) &&
        value.participantIds.size in 1..MaximumChatParticipants &&
        value.participantIds == value.participantIds.distinct().sorted() &&
        value.participantIds.all(::validMemberIdentity) &&
        value.fence.memberId in value.participantIds &&
        (value.participantIds.size != 2 || value.title == null) &&
        (value.title == null ||
            value.title.isNotBlank() &&
            value.title == value.title.trim() &&
            value.title.toByteArray(Charsets.UTF_8).size <= MaximumChatTitleBytes)

private fun boundedPendingChatCreateEncoding(value: String): Boolean =
    value.length <= MaximumPendingChatCreateBytes &&
        value.toByteArray(Charsets.UTF_8).size <= MaximumPendingChatCreateBytes

internal fun encodePendingChatCreates(values: Collection<PendingChatCreate>): String {
    require(values.size <= MaximumPendingChatCreates) {
        localized("Finish an earlier saved Chat before starting another.")
    }
    require(values.all(::validPendingChatCreate)) {
        "A saved Chat creation is invalid."
    }
    require(values.map(PendingChatCreate::id).distinct().size == values.size) {
        localized("Saved Chat creation identities are duplicated.")
    }
    val encoded = JSONArray(values.map { pending ->
        JSONObject()
            .put("id", pending.id)
            .put("community_origin", pending.fence.communityOrigin)
            .put("account_id", pending.fence.accountId)
            .put("member_id", pending.fence.memberId)
            .put("participant_ids", JSONArray(pending.participantIds))
            .put("title", pending.title)
    }).toString()
    require(boundedPendingChatCreateEncoding(encoded)) {
        localized("Saved Chat creations use too much local storage.")
    }
    return encoded
}

internal fun decodePendingChatCreates(encoded: String): List<PendingChatCreate> = runCatching {
    require(boundedPendingChatCreateEncoding(encoded))
    val array = JSONArray(encoded)
    require(array.length() <= MaximumPendingChatCreates)
    val values = buildList(array.length()) {
        repeat(array.length()) { index ->
            val item = array.getJSONObject(index)
            val participantValues = item.getJSONArray("participant_ids")
            require(participantValues.length() <= MaximumChatParticipants)
            val participants = buildList(participantValues.length()) {
                repeat(participantValues.length()) {
                    add(participantValues.getString(it))
                }
            }
            add(
                PendingChatCreate(
                    id = item.getString("id"),
                    fence = PendingChatCreateFence(
                        communityOrigin = item.getString("community_origin"),
                        accountId = item.getString("account_id"),
                        memberId = item.getString("member_id"),
                    ),
                    participantIds = participants,
                    title = if (item.has("title") && !item.isNull("title")) {
                        item.getString("title")
                    } else {
                        null
                    },
                ),
            )
        }
    }
    require(values.all(::validPendingChatCreate))
    require(values.map(PendingChatCreate::id).distinct().size == values.size)
    require(values.distinctBy {
        listOf(
            it.fence.communityOrigin,
            it.fence.accountId,
            it.fence.memberId,
            it.participantIds.joinToString("\u0000"),
            it.title,
        )
    }.size == values.size)
    values
}.getOrDefault(emptyList())

internal class PendingChatCreateOwner(
    private val write: suspend (String) -> Unit,
    private val discardPersistedState: suspend () -> Unit = { write("[]") },
    private val onUnrecoverablePersistence: suspend () -> Unit = {
        error(localized("Saved Chat retry state could not be invalidated safely."))
    },
) {
    private val pending = linkedMapOf<String, PendingChatCreate>()
    private val delivering = mutableSetOf<String>()
    private val persistence = Mutex()

    fun restore(values: Collection<PendingChatCreate>) {
        encodePendingChatCreates(values)
        pending.clear()
        delivering.clear()
        values.forEach { pending[it.id] = it }
    }

    suspend fun prepare(
        fence: PendingChatCreateFence,
        selectedParticipantIds: List<String>,
        title: String?,
        createId: () -> String,
    ): PendingChatCreate = withContext(NonCancellable) {
        persistence.withLock {
            require(fence.communityOrigin.isNotEmpty() &&
                validAccountIdentity(fence.accountId) &&
                validMemberIdentity(fence.memberId)) {
                localized("Chat creation requires an authenticated community.")
            }
            val payload = canonicalChatCreatePayload(
                fence.memberId, selectedParticipantIds, title,
            )
            pending.values.firstOrNull {
                it.fence == fence && it.participantIds == payload.participantIds &&
                    it.title == payload.title
            }?.let { return@withLock it }

            require(pending.size < MaximumPendingChatCreates) {
                localized("Finish an earlier saved Chat before starting another.")
            }
            val value = PendingChatCreate(
                id = createId(),
                fence = fence,
                participantIds = payload.participantIds,
                title = payload.title,
            )
            require(value.id !in pending && validPendingChatCreate(value)) {
                localized("Couldn’t allocate a valid Chat identity.")
            }
            val encoded = encodePendingChatCreates(pending.values + value)
            try {
                write(encoded)
            } catch (failure: Exception) {
                throw IllegalStateException(
                    localized("Couldn’t save this Chat for safe retry. Please try again."),
                    failure,
                )
            }
            pending[value.id] = value
            value
        }
    }

    fun beginDelivery(value: PendingChatCreate): Boolean =
        pending[value.id] == value && delivering.add(value.id)

    fun finishDelivery(value: PendingChatCreate) {
        delivering -= value.id
    }

    fun containsExact(value: PendingChatCreate): Boolean = pending[value.id] == value

    suspend fun remove(value: PendingChatCreate): Boolean {
        var unrecoverable = false
        val removed = withContext(NonCancellable) {
            persistence.withLock {
                if (pending[value.id] != value) return@withLock false
                val result = replaceRetryStateFailClosed(
                    replacement = encodePendingChatCreates(
                        pending.values.filterNot { it.id == value.id },
                    ),
                    replace = write,
                    discardAll = discardPersistedState,
                )
                if (result == RetryStatePersistenceResult.Replaced) {
                    pending.remove(value.id)
                    delivering -= value.id
                } else {
                    pending.clear()
                    delivering.clear()
                }
                unrecoverable = result == RetryStatePersistenceResult.Unrecoverable
                true
            }
        }
        if (unrecoverable) onUnrecoverablePersistence()
        return removed
    }

    suspend fun discardMatching(
        matches: (PendingChatCreate) -> Boolean,
    ): List<PendingChatCreate> {
        var unrecoverable = false
        val removed = withContext(NonCancellable) {
            persistence.withLock {
                val removed = pending.values.filter(matches)
                if (removed.isEmpty()) return@withLock emptyList()
                val removedIds = removed.mapTo(mutableSetOf(), PendingChatCreate::id)
                val result = replaceRetryStateFailClosed(
                    replacement = encodePendingChatCreates(
                        pending.values.filterNot { it.id in removedIds },
                    ),
                    replace = write,
                    discardAll = discardPersistedState,
                )
                if (result == RetryStatePersistenceResult.Replaced) {
                    removedIds.forEach {
                        pending.remove(it)
                        delivering -= it
                    }
                } else {
                    pending.clear()
                    delivering.clear()
                }
                unrecoverable = result == RetryStatePersistenceResult.Unrecoverable
                removed
            }
        }
        if (unrecoverable) onUnrecoverablePersistence()
        return removed
    }

    suspend fun clear(): RetryStatePersistenceResult {
        var unrecoverable = false
        var persistenceResult = RetryStatePersistenceResult.Replaced
        withContext(NonCancellable) {
            persistence.withLock {
                val result = replaceRetryStateFailClosed(
                    replacement = "[]",
                    replace = write,
                    discardAll = discardPersistedState,
                )
                pending.clear()
                delivering.clear()
                unrecoverable = result == RetryStatePersistenceResult.Unrecoverable
                persistenceResult = result
            }
        }
        if (unrecoverable) onUnrecoverablePersistence()
        return persistenceResult
    }

    suspend fun forget() = withContext(NonCancellable) {
        persistence.withLock {
            pending.clear()
            delivering.clear()
        }
    }

    fun eligible(fence: PendingChatCreateFence): List<PendingChatCreate> =
        pending.values.filter { it.belongsTo(fence) }

    fun values(): List<PendingChatCreate> = pending.values.toList()
}

internal fun exactChatCreateResponse(
    pending: PendingChatCreate,
    response: Chat,
): Boolean {
    val validResponseId = response.id.isNotEmpty() && response.id != "index" &&
        response.id.toByteArray(Charsets.UTF_8).size <= 256
    val sameParticipants = response.participantIds.size == pending.participantIds.size &&
        response.participantIds.distinct().sorted() == pending.participantIds
    return validResponseId && sameParticipants && response.title == pending.title
}
