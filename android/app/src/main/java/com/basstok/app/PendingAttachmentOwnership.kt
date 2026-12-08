package com.basstok.app

private const val MaximumPersistedReadGrants = 256

/**
 * The exact tenant and verified principal that own one durable local mutation
 * or staging-cleanup record. This authority comes from the records themselves,
 * never from a disposable presentation snapshot.
 */
internal data class PrivateStateOwnerIdentity(
    val communityOrigin: String,
    val accountId: String,
    val memberId: String,
)

internal fun privateStateOwnerIdentities(
    pendingWrites: Collection<PendingWrite>,
    pendingChatCreates: Collection<PendingChatCreate>,
    stagedAttachments: Collection<StagedAttachment>,
): Set<PrivateStateOwnerIdentity> = buildSet {
    pendingWrites.forEach { pending ->
        add(PrivateStateOwnerIdentity(
            communityOrigin = pending.communityOrigin,
            accountId = pending.accountId,
            memberId = pending.authorMemberId,
        ))
    }
    pendingChatCreates.forEach { pending ->
        add(PrivateStateOwnerIdentity(
            communityOrigin = pending.fence.communityOrigin,
            accountId = pending.fence.accountId,
            memberId = pending.fence.memberId,
        ))
    }
    stagedAttachments.forEach { staged ->
        add(PrivateStateOwnerIdentity(
            communityOrigin = staged.scope.communityOrigin,
            accountId = staged.scope.accountId,
            memberId = staged.scope.memberId,
        ))
    }
}

internal fun hasIncompatiblePrivateStateOwner(
    pendingWrites: Collection<PendingWrite>,
    pendingChatCreates: Collection<PendingChatCreate>,
    stagedAttachments: Collection<StagedAttachment>,
    resolvedOrigin: String,
    resolvedAccountId: String,
    verifiedMemberId: String?,
): Boolean = privateStateOwnerIdentities(
    pendingWrites,
    pendingChatCreates,
    stagedAttachments,
).any { owner ->
    owner.communityOrigin != resolvedOrigin ||
        owner.accountId != resolvedAccountId ||
        owner.memberId != verifiedMemberId
}

/**
 * Resolves cleanup candidates against every remaining bounded local owner.
 * Callers omit the staged/outbox owners they are in the process of removing.
 */
internal fun pendingAttachmentUrisWithoutOwners(
    candidates: Collection<String>,
    remainingStagedAttachments: Collection<StagedAttachment>,
    remainingPendingWrites: Collection<PendingWrite>,
): List<String> {
    val ownedUris = buildSet {
        remainingStagedAttachments.forEach { add(it.uri) }
        remainingPendingWrites.forEach { addAll(it.attachmentUris) }
    }
    return candidates.asSequence()
        .distinct()
        .filterNot(ownedUris::contains)
        .toList()
}

/**
 * Produces a bounded startup release plan from grants held by this app only.
 * A null result refuses an unexpectedly large ambient-authority set.
 */
internal fun unownedPersistedReadGrantUris(
    heldReadGrantUris: Collection<String>,
    durableOwnerUris: Collection<String>,
): List<String>? {
    if (heldReadGrantUris.size > MaximumPersistedReadGrants) return null
    val ownedUris = durableOwnerUris.toHashSet()
    return heldReadGrantUris.asSequence()
        .distinct()
        .filterNot(ownedUris::contains)
        .toList()
}

/** Bounded per-composer fence for replacement operations that suspend. */
internal class StagedAttachmentOperationFence {
    private var nextGeneration = 0L
    private val currentGenerations = mutableMapOf<StagedAttachmentScope, Long>()

    fun begin(scope: StagedAttachmentScope): Long {
        check(
            scope in currentGenerations ||
                currentGenerations.size < MaximumActiveAttachmentScopes,
        ) { localized("Too many active attachment replacement operations.") }
        val generation = ++nextGeneration
        currentGenerations[scope] = generation
        return generation
    }

    fun accepts(scope: StagedAttachmentScope, generation: Long): Boolean =
        currentGenerations[scope] == generation

    fun invalidate(scope: StagedAttachmentScope) {
        currentGenerations.remove(scope)
    }

    fun invalidateMatching(matches: (StagedAttachmentScope) -> Boolean) {
        currentGenerations.keys.removeAll(matches)
    }

    fun clear() {
        currentGenerations.clear()
    }
}

/** One monotonic owner for user-requested community connection attempts. */
internal class LatestConnectAttemptFence {
    private val monitor = Any()
    private var latestGeneration = 0L

    fun begin(): Long = synchronized(monitor) {
        check(latestGeneration != Long.MAX_VALUE) {
            localized("The connection-attempt generation is exhausted.")
        }
        ++latestGeneration
    }

    fun accepts(generation: Long): Boolean = synchronized(monitor) {
        latestGeneration == generation
    }

    fun snapshot(): Long = synchronized(monitor) { latestGeneration }

    fun invalidate() {
        synchronized(monitor) {
            check(latestGeneration != Long.MAX_VALUE) {
                localized("The connection-attempt generation is exhausted.")
            }
            ++latestGeneration
        }
    }

    /** Prevents a newer begin() from entering during one bounded durable write. */
    fun <T> runIfCurrent(generation: Long, action: () -> T): T? =
        synchronized(monitor) {
            if (latestGeneration == generation) action() else null
        }
    }
