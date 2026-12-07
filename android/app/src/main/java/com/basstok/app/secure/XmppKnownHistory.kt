package com.basstok.app.secure

import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.XmppHistoryLifecycle
import com.basstok.app.api.XmppHistorySegment
import com.basstok.app.api.XmppHistorySelection
import com.basstok.app.api.xmppAccountEndpoint
import com.basstok.app.api.xmppHistorySelection
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal enum class XmppHistoryOutcome { Complete, More, Empty }
private enum class PendingSelection { Selected, Absent, More }

internal class XmppHistoryKeyRequired : Exception("The selected Messages backup requires its recovery key")

internal class XmppKnownHistory(
    private val api: BasstokApi,
    private val installation: XmppInstallation,
    private val readSegment: suspend BasstokApi.(String) -> XmppHistorySegment,
    private val appendSegment: suspend BasstokApi.(ULong, XmppHistoryPosition, ByteArray, XmppLocalLogin) -> XmppHistorySelection,
    private val maintainHistory: suspend BasstokApi.(XmppHistoryLifecycle, ULong, String?, XmppLocalLogin) -> XmppHistorySelection,
) {
    private val owner get() = installation.historyOwner
    private val store get() = installation.restoredHistory
    private val provider get() = installation.historyBlockStore

    suspend fun selection(): XmppHistorySelection = withContext(Dispatchers.IO) {
        operation.withLock { currentSelection() }
    }

    private suspend fun readSelection(): XmppHistorySelection {
        installation.requireHistoryAuthority()
        if (!installation.endpoint.readableHistoryRecovery || api.xmppAccountEndpoint() != installation.endpoint)
            throw XmppAccessUnavailable()
        return api.xmppHistorySelection().also { installation.requireHistoryAuthority() }
    }

    private suspend fun currentSelection(): XmppHistorySelection = readSelection().also { reconcileClear(it) }

    private fun XmppHistoryClear.generationRetired(selection: XmppHistorySelection) =
        selection.revision > revision && (selection.epoch != epoch || selection.keyId != keyId)

    private fun XmppHistoryClear.confirmed(selection: XmppHistorySelection) =
        selection.revision == revision + 1uL && selection.head == null && selection.pendingRequestId == null

    private suspend fun reconcileClear(current: XmppHistorySelection) {
        val clear = store.pendingClear()?.takeIf { it.generationRetired(current) } ?: return
        installation.requireHistoryAuthority()
        val providerConfirmed = provider.remove(clear.epoch, clear.keyId)
        installation.requireHistoryAuthority()
        store.finishClear(clear, providerConfirmed)
    }

    suspend fun recoveryCode(): String = withContext(Dispatchers.IO) {
        val remote = selection()
        val key = exactLocalKey(remote)
        try {
            historyKeyCode(key.bytes)
        } finally { key.bytes.fill(0) }
    }

    suspend fun canUseAutomaticBackup(): Boolean {
        installation.requireHistoryAuthority()
        return provider.available()
    }

    suspend fun automaticPreference(remote: XmppHistorySelection): Boolean? = withContext(Dispatchers.IO) {
        installation.requireHistoryAuthority()
        val preference = store.automaticBackup()
        if (preference != null) return@withContext preference.enabled &&
            (remote.head != null || preference.revision == remote.revision)
        if (remote.head == null) return@withContext null
        val key = store.key() ?: return@withContext null
        try {
            // Earlier app versions let the owner save this exact backup key separately.
            // An imported OS key also retains that existing choice after a reinstall.
            (key.epoch == remote.epoch && key.id == remote.keyId && ensureProviderKey(key, allowStore = false)).takeIf { it }
        } finally { key.bytes.fill(0) }
    }

    suspend fun setAutomatic(enabled: Boolean, expectedRevision: ULong? = null): Boolean = withContext(Dispatchers.IO) {
        require(enabled == (expectedRevision != null))
        operation.withLock {
            installation.requireHistoryAuthority()
            if (enabled) {
                if (!provider.available()) return@withLock false
                val remote = currentSelection()
                check(remote.revision == expectedRevision && !remote.retirementPending && remote.pendingRequestId == null)
            }
            installation.requireHistoryAuthority()
            store.setAutomaticBackup(expectedRevision)
            true
        }
    }

    suspend fun restoreAutomatically(): XmppHistoryOutcome? = withContext(Dispatchers.IO) {
        operation.withLock {
            installation.requireHistoryAuthority()
            if (store.automaticBackup()?.enabled == false || !provider.available()) return@withLock null
            val remote = currentSelection()
            val epoch = remote.epoch ?: return@withLock null
            val keyId = checkNotNull(remote.keyId)
            val local = store.key()
            try {
                val progress = store.restored()
                if (local?.epoch == epoch && local.id == keyId && progress?.head == remote.head) {
                    if (progress?.next == null) return@withLock XmppHistoryOutcome.Complete
                    return@withLock restoreSelected(remote, local.bytes)
                }
            } finally { local?.bytes?.fill(0) }
            restoreProviderKey(remote).second
        }
    }

    suspend fun restoreFromAndroid(): Pair<XmppHistoryKeyStatus, XmppHistoryOutcome?> = withContext(Dispatchers.IO) {
        operation.withLock { restoreProviderKey(currentSelection()) }
    }

    private suspend fun restoreProviderKey(remote: XmppHistorySelection): Pair<XmppHistoryKeyStatus, XmppHistoryOutcome?> {
        val epoch = remote.epoch ?: return XmppHistoryKeyStatus.Missing to null
        val keyId = checkNotNull(remote.keyId)
        val result = provider.get(epoch, keyId)
        val bytes = result.bytes ?: return result.status to null
        try {
            check(result.status == XmppHistoryKeyStatus.Available && bytes.size == 32)
            installation.requireHistoryAuthority()
            val fresh = currentSelection()
            if (fresh.epoch != epoch || fresh.keyId != keyId) throw XmppHistoryKeyRequired()
            return result.status to restoreSelected(fresh, bytes)
        } finally { bytes.fill(0) }
    }

    private suspend fun restoreSelected(remote: XmppHistorySelection, bytes: ByteArray): XmppHistoryOutcome {
        try {
            return restoreFrom(remote, bytes, freshCursor = false)
        } catch (failure: ApiFailure) {
            if (failure.status != 409 || failure.code != "xmpp_recovery_conflict") throw failure
            val fresh = currentSelection()
            if (fresh.epoch != remote.epoch || fresh.keyId != remote.keyId) throw XmppHistoryKeyRequired()
            installation.requireHistoryAuthority()
            return restoreFrom(fresh, bytes, freshCursor = true)
        }
    }

    private fun exactLocalKey(remote: XmppHistorySelection): XmppHistoryKey {
        val key = store.key()
        if (key != null && key.epoch == remote.epoch && key.id == remote.keyId) return key
        key?.bytes?.fill(0)
        val pending = store.pendingKey()
        if (pending != null && pending.epoch == remote.epoch && pending.id == remote.keyId) return pending
        pending?.bytes?.fill(0)
        throw XmppHistoryKeyRequired()
    }

    suspend fun canDiscard(selection: XmppHistorySelection): Boolean = withContext(Dispatchers.IO) {
        val id = selection.pendingRequestId ?: return@withContext false
        store.statusForPending()?.position?.requestId != id
    }

    suspend fun maintain(action: XmppHistoryLifecycle, expected: XmppHistorySelection,
                         progress: suspend (XmppHistorySelection) -> Unit): XmppHistorySelection {
        var current = maintainStep(action, expected)
        if (current.retirementPending && action != XmppHistoryLifecycle.Discard) progress(current)
        // A single confirmed action advances the selected retirement in paced, exact requests.
        while (action != XmppHistoryLifecycle.Discard && current.retirementPending) {
            delay(1_000)
            current = maintainStep(XmppHistoryLifecycle.Retire, current)
            if (current.retirementPending) progress(current)
        }
        return current
    }

    private suspend fun maintainStep(action: XmppHistoryLifecycle, expected: XmppHistorySelection): XmppHistorySelection =
        installation.withHistoryDevice { _, login ->
            operation.withLock { maintainSelected(action, expected, login) }
        }

    private suspend fun maintainSelected(action: XmppHistoryLifecycle, expected: XmppHistorySelection,
                                         login: XmppLocalLogin): XmppHistorySelection {
        val current = currentSelection()
        require(current == expected)
        if (action == XmppHistoryLifecycle.Clear) return clearSelected(current, login)
        val discard = action == XmppHistoryLifecycle.Discard
        val id = if (discard) {
            check(canDiscard(current))
            checkNotNull(current.pendingRequestId)
        } else {
            check(current.retirementPending)
            null
        }
        installation.requireHistoryAuthority()
        val result = api.maintainHistory(action, current.revision, id, login)
        installation.requireHistoryAuthority()
        check(result.head == current.head)
        if (discard) check(result.revision > current.revision && result.pendingRequestId == null)
        else check(result.revision == current.revision && result.pendingRequestId == current.pendingRequestId)
        return result
    }

    private suspend fun clearSelected(current: XmppHistorySelection, login: XmppLocalLogin): XmppHistorySelection {
        check(current.head != null && current.pendingRequestId == null && !current.retirementPending)
        installation.requireHistoryAuthority()
        val previous = store.pendingClear()
        // Keep a retired generation's cleanup while the provider is unavailable.
        check(previous == null || !previous.generationRetired(current))
        val clear = previous?.takeIf {
            it.revision == current.revision && it.head == current.head && it.epoch == current.epoch && it.keyId == current.keyId
        } ?: XmppHistoryClear(current.revision, checkNotNull(current.epoch), checkNotNull(current.keyId),
            current.head, newHistoryToken())
        store.stageClear(clear)
        val result = try {
            api.maintainHistory(XmppHistoryLifecycle.Clear, clear.revision, clear.requestId, login)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure is ApiFailure && failure.status in 400..499) throw failure
            val readback = try {
                readSelection()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                throw failure
            }
            if (!clear.confirmed(readback)) {
                reconcileClear(readback)
                throw failure
            }
            readback
        }
        check(clear.confirmed(result))
        reconcileClear(result)
        return result
    }

    suspend fun backup(): XmppHistoryOutcome =
        checkNotNull(backupStep(automatic = false))

    suspend fun backupAutomatically(): XmppHistoryOutcome? {
        val mightBeEnabled = withContext(Dispatchers.IO) {
            installation.requireHistoryAuthority()
            store.automaticBackup()?.enabled ?: store.key()?.let { it.bytes.fill(0); true } ?: false
        }
        if (!mightBeEnabled || !provider.available()) return null
        return backupStep(automatic = true)
    }

    private suspend fun backupStep(automatic: Boolean): XmppHistoryOutcome? =
        installation.withHistoryDevice { device, login ->
            operation.withLock {
                val preference = store.automaticBackup()
                val enabled = preference?.enabled
                if (automatic && enabled == false) return@withLock null
                val remote = currentSelection()
                val pending = store.statusForPending()
                // Only consent to this exact empty selection can start a new backup.
                if (automatic && (remote.retirementPending ||
                        (remote.head == null && preference?.revision != remote.revision) ||
                        (remote.pendingRequestId != null && remote.pendingRequestId != pending?.position?.requestId)))
                    return@withLock null
                if (pending != null) {
                    if (reconcile(remote, pending) != PendingSelection.Absent) return@withLock XmppHistoryOutcome.More
                    // An unchanged selection may still own our staged write. Resolve that exact request.
                    if (remote.revision == pending.revision) {
                        if (automatic) {
                            val key = checkNotNull(store.pendingKey())
                            try {
                                check(key.epoch == pending.position.epoch && key.id == pending.position.keyId)
                                if (!ensureProviderKey(key, allowStore = enabled == true)) return@withLock null
                            } finally { key.bytes.fill(0) }
                        }
                        append(pending, login)
                        return@withLock XmppHistoryOutcome.More
                    }
                    installation.requireHistoryAuthority()
                    store.finish(pending, committed = false)
                }
                val existing = store.key()
                val key = if (remote.head == null) {
                    existing?.bytes?.fill(0)
                    XmppHistoryKey(newHistoryToken(), newHistoryToken(), newHistoryKey())
                } else {
                    if (existing == null || existing.epoch != remote.epoch || existing.id != remote.keyId) {
                        existing?.bytes?.fill(0)
                        if (automatic) return@withLock null
                        throw XmppHistoryKeyRequired()
                    }
                    existing
                }
                try {
                    val deviceId = device.historyDeviceId()
                    val after = store.backedUpThrough(deviceId, key.epoch)
                    val batch = device.knownHistoryBatch(after)
                    if (batch == null) {
                        if (remote.head == null) return@withLock XmppHistoryOutcome.Empty
                        if (automatic && enabled == true && !ensureProviderKey(key, allowStore = true)) return@withLock null
                        return@withLock XmppHistoryOutcome.Complete
                    }
                    if (automatic && enabled != true && !ensureProviderKey(key, allowStore = false)) return@withLock null
                    val ordinal = remote.ordinal ?: 0uL
                    check(ordinal < ULong.MAX_VALUE)
                    val position = XmppHistoryPosition(key.epoch, key.id, ordinal + 1uL, remote.head, newHistoryToken())
                    val sealed = sealKnownHistory(owner, position, batch.rows, key.bytes)
                    val attempt = XmppPendingHistory(remote.revision, position, deviceId, batch.through, sealed)
                    installation.requireHistoryAuthority()
                    store.stage(attempt, key)
                    // Keep the same exact staged key through provider failure or a process death.
                    if (automatic && enabled == true && !ensureProviderKey(key, allowStore = true)) return@withLock null
                    val selected = append(attempt, login)
                    if (selected && device.knownHistoryBatch(batch.through) == null) XmppHistoryOutcome.Complete
                    else XmppHistoryOutcome.More
                } finally { key.bytes.fill(0) }
            }
        }

    private suspend fun ensureProviderKey(key: XmppHistoryKey, allowStore: Boolean): Boolean {
        val result = provider.get(key.epoch, key.id)
        result.bytes?.let { bytes ->
            return try {
                result.status == XmppHistoryKeyStatus.Available && bytes.size == 32 &&
                    java.security.MessageDigest.isEqual(key.bytes, bytes)
            } finally { bytes.fill(0) }
        }
        if (result.status != XmppHistoryKeyStatus.Missing || !allowStore) return false
        installation.requireHistoryAuthority()
        return provider.put(key)
    }

    /** A foreground restore imports bounded pages and preserves the previous local receipts on failure. */
    suspend fun restore(code: String): XmppHistoryOutcome {
        val bytes = historyKeyFromCode(code)
        return try { restore(bytes) } finally { bytes.fill(0) }
    }

    private suspend fun restore(bytes: ByteArray): XmppHistoryOutcome = withContext(Dispatchers.IO) {
        operation.withLock {
            restoreSelected(currentSelection(), bytes)
        }
    }

    private suspend fun restoreFrom(remote: XmppHistorySelection, bytes: ByteArray,
                                    freshCursor: Boolean): XmppHistoryOutcome {
        val head = remote.head ?: return XmppHistoryOutcome.Empty
        val key = XmppHistoryKey(checkNotNull(remote.epoch), checkNotNull(remote.keyId), bytes)
        val saved = store.restored()?.takeIf { it.head == head && !freshCursor }
        val restoredPrefix = store.restoredPrefix(key.epoch, key.id)
        var next = if (saved != null) saved.next else headCursor(remote)
        if (next == null) {
            // The completed cursor and this key were saved with the authenticated segments.
            val existing = checkNotNull(store.key())
            try {
                if (existing.epoch != key.epoch || existing.id != key.id ||
                    !java.security.MessageDigest.isEqual(existing.bytes, bytes))
                    throw XmppHistoryKeyRequired()
            } finally { existing.bytes.fill(0) }
        }
        repeat(PageLimit) {
            val cursor = next ?: return XmppHistoryOutcome.Complete
            val segment = readSegment(remote, cursor)
            val rows = openKnownHistory(owner, segment.position, segment.sealed, bytes)
            next = segment.following()?.takeUnless { it.id == restoredPrefix }
            installation.requireHistoryAuthority()
            store.import(XmppHistoryProgress(head, next), rows, key)
        }
        return if (next == null) XmppHistoryOutcome.Complete else XmppHistoryOutcome.More
    }

    private suspend fun append(pending: XmppPendingHistory, login: XmppLocalLogin): Boolean {
        installation.requireHistoryAuthority()
        val selection = api.appendSegment(pending.revision, pending.position, pending.sealed, login)
        val outcome = reconcile(selection, pending)
        check(outcome != PendingSelection.Absent) { "The selected backup does not match the requested ciphertext" }
        return outcome == PendingSelection.Selected
    }

    private suspend fun reconcile(remote: XmppHistorySelection, pending: XmppPendingHistory): PendingSelection {
        return try {
            reconcileSelected(remote, pending, freshCursor = false)
        } catch (failure: ApiFailure) {
            if (failure.status != 409 || failure.code != "xmpp_recovery_conflict") throw failure
            reconcileSelected(currentSelection(), pending, freshCursor = true)
        }
    }

    private suspend fun reconcileSelected(remote: XmppHistorySelection, pending: XmppPendingHistory,
                                          freshCursor: Boolean): PendingSelection {
        val position = pending.position
        if (remote.epoch != position.epoch || remote.keyId != position.keyId ||
            remote.ordinal == null || remote.ordinal < position.ordinal) return PendingSelection.Absent
        val head = checkNotNull(remote.head)
        val saved = store.pendingProgress()?.takeIf { !freshCursor && it.head == head }
        return scanPending(remote, saved?.next ?: headCursor(remote), pending)
    }

    private suspend fun scanPending(remote: XmppHistorySelection, start: XmppHistoryContinuation,
                                    pending: XmppPendingHistory): PendingSelection {
        var next = start
        repeat(PageLimit) {
            val observed = readSegment(remote, next)
            if (observed.position.ordinal == pending.position.ordinal) {
                if (observed.position.requestId != pending.position.requestId) return PendingSelection.Absent
                check(observed.position == pending.position && observed.digest == knownHistoryDigest(pending.sealed))
                installation.requireHistoryAuthority()
                store.finish(pending, committed = true)
                return PendingSelection.Selected
            }
            next = checkNotNull(observed.following())
        }
        installation.requireHistoryAuthority()
        store.advancePending(XmppHistoryProgress(checkNotNull(remote.head), next))
        return PendingSelection.More
    }

    private fun headCursor(remote: XmppHistorySelection): XmppHistoryContinuation =
        XmppHistoryContinuation(checkNotNull(remote.head), checkNotNull(remote.ordinal), checkNotNull(remote.cursor))

    private fun XmppHistorySegment.following(): XmppHistoryContinuation? =
        position.previous?.let { XmppHistoryContinuation(it, position.ordinal - 1uL, checkNotNull(nextCursor)) }

    private suspend fun readSegment(remote: XmppHistorySelection, supplied: XmppHistoryContinuation): XmppHistorySegment {
        installation.requireHistoryAuthority()
        val segment = api.readSegment(supplied.cursor)
        check(segment.id == supplied.id && segment.position.ordinal == supplied.ordinal &&
            segment.position.epoch == remote.epoch && segment.position.keyId == remote.keyId &&
            segment.nextCursor != supplied.cursor)
        return segment
    }

    private companion object {
        const val PageLimit = 12
        val operation = Mutex()
    }
}
