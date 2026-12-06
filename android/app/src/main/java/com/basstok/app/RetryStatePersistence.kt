package com.basstok.app

import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext

/**
 * Result of replacing authorization-scoped retry bytes during revocation.
 * A precise replacement is preferred. If that cannot be proven durable, the
 * whole retry key is removed rather than leaving a closed mutation eligible.
 */
internal enum class RetryStatePersistenceResult {
    Replaced,
    DiscardedAll,
    Unrecoverable,
}

internal suspend fun replaceRetryStateFailClosed(
    replacement: String,
    replace: suspend (String) -> Unit,
    discardAll: suspend () -> Unit,
): RetryStatePersistenceResult = withContext(NonCancellable) {
    try {
        replace(replacement)
        RetryStatePersistenceResult.Replaced
    } catch (_: Exception) {
        try {
            discardAll()
            RetryStatePersistenceResult.DiscardedAll
        } catch (_: Exception) {
            RetryStatePersistenceResult.Unrecoverable
        }
    }
}

/**
 * Establishes an independent durable credential-refusal boundary first. The
 * encrypted preference bytes are then only an inert reference, so failure to
 * delete those bytes cannot make a stale retry eligible after process
 * reconstruction or after a later sign-in attempt.
 *
 * Failure of [invalidateCredential] is intentionally propagated: callers may
 * not claim a terminal fail-closed transition unless Android Keystore proved
 * that authentication remains refused until retry cleanup succeeds.
 */
internal suspend fun invalidateSessionCredentialFailClosed(
    invalidateCredential: suspend () -> Unit,
    clearSessionReference: suspend () -> Unit,
): Unit = withContext(NonCancellable) {
    invalidateCredential()
    try {
        clearSessionReference()
    } catch (_: Exception) {
        // The credential is already durably unusable. A stale encrypted
        // preference reference is inert and can be retried during cleanup.
    }
}

/** Drops a durable local-resource owner only after cleanup is proven. */
internal suspend fun discardDurableCleanupOwnerFailClosed(
    cleanup: suspend () -> Boolean,
    discardOwner: suspend () -> Unit,
): Boolean = withContext(NonCancellable) {
    if (!cleanup()) return@withContext false
    try {
        discardOwner()
        true
    } catch (_: Exception) {
        // A stale owner can safely retry already-completed cleanup.
        false
    }
}
