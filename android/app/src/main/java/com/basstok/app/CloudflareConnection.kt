package com.basstok.app

import com.basstok.app.api.ApiFailure
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex


internal data class CloudflarePresentation(val status: CloudflareStatus? = null, val busy: Boolean = false,
    val notice: String? = null, val canFinish: Boolean = false, val inspection: CloudflareDnsInspection? = null,
    val ownershipVerified: Boolean = false, val nativePreview: CloudflareNativePreview? = null,
    val nativePrepared: Boolean = false)

internal class CloudflareConnection(
    val claim: DnsClaim,
    private val accountId: String,
    private val current: () -> Unit,
    private val authorize: suspend () -> Unit,
    private val read: suspend () -> CloudflareStatus,
    private val begin: suspend () -> CloudflareStart,
    private val complete: suspend (String) -> Unit,
    private val verify: suspend () -> DnsClaimState,
    private val disconnect: suspend () -> Unit,
    private val inspect: suspend () -> CloudflareDnsInspection,
    private val assign: suspend (CloudflareDnsRecord) -> CloudflareDnsInspection,
    private val release: suspend (String) -> CloudflareDnsInspection,
    private val update: suspend (CloudflareDnsAssignment, CloudflareDnsRecord) -> CloudflareDnsInspection,
    private val reconcile: suspend (CloudflareDnsAssignment) -> CloudflareDnsInspection,
    private val delete: suspend (CloudflareDnsAssignment) -> CloudflareDnsInspection,
    private val create: suspend (CloudflareDnsRecordInput) -> CloudflareDnsInspection,
    private val reconcileCreation: suspend (CloudflareDnsCreation) -> CloudflareDnsInspection,
    private val previewNative: suspend () -> CloudflareNativePreview,
    private val prepareNative: suspend (CloudflareNativePreview) -> Unit,
    private val now: () -> ULong = { (System.currentTimeMillis() / 1000).toULong() },
) {
    private val mutable = MutableStateFlow(CloudflarePresentation())
    val presentation = mutable.asStateFlow()
    private val operation = Mutex()
    private var browserAttempt: CloudflareStart? = null
    private var attemptedId: String? = null

    private fun ready(status: CloudflareStatus): Boolean = !status.nativeDnsActive && status.available && !status.revocationPending &&
        status.authorization?.let { it.state == CloudflareAuthorizationState.Ready && it.expiresAt > now() && it.id != attemptedId } == true

    private suspend fun reload(): CloudflareStatus {
        current()
        val status = read()
        current()
        mutable.value = mutable.value.copy(status = status, canFinish = ready(status), inspection = null,
            ownershipVerified = mutable.value.ownershipVerified || claim.state != DnsClaimState.Pending)
        if (!status.nativeDnsActive && status.authorization?.state == CloudflareAuthorizationState.Exchanging)
            mutable.value = mutable.value.copy(notice = "Cloudflare could not confirm the last connection attempt. Start a new connection.")
        return status
    }

    private suspend fun run(failureNotice: String = "Cloudflare authorization could not finish. Read the current status before trying again.",
        action: suspend () -> Unit) {
        if (!operation.tryLock()) return
        mutable.value = mutable.value.copy(busy = true, notice = null, inspection = null, nativePreview = null)
        try { current(); action(); current() }
        catch (cancelled: CancellationException) {
            browserAttempt = null
            mutable.value = CloudflarePresentation()
            throw cancelled
        } catch (failure: Exception) {
            browserAttempt = null
            mutable.value = CloudflarePresentation(busy = true,
                notice = if (failure is ApiFailure && failure.status == 409 && failure.code == "dns_spf_conflict")
                    "This name already has an SPF record. Edit that record to keep existing senders instead of adding another." else failureNotice)
            if (failure !is ApiFailure || failure.status !in listOf(401, 403)) {
                try { reload() }
                catch (cancelled: CancellationException) { mutable.value = CloudflarePresentation(); throw cancelled }
                catch (_: Exception) { mutable.value = mutable.value.copy(status = null, canFinish = false) }
            }
        } finally { mutable.value = mutable.value.copy(busy = false); operation.unlock() }
    }

    suspend fun refresh() = run { reload() }

    suspend fun connect(openBrowser: (String) -> Unit) = run {
        browserAttempt = null
        authorize(); current()
        val status = reload()
        check(status.available && !status.revocationPending && !status.nativeDnsActive)
        val started = begin()
        current()
        check(started.expiresAt > now())
        browserAttempt = started
        openBrowser(started.authorizationUrl)
    }

    suspend fun returned(link: CloudflareReturn? = null) = run {
        val started = browserAttempt
        if (link != null && (started == null || link.returnUrl != started.returnUrl ||
                link.accountId != accountId || link.claimId != claim.id)) return@run
        browserAttempt = null
        if (link != null && link.result != CloudflareReturnResult.Received) attemptedId = started?.id
        val status = reload()
        if (status.nativeDnsActive) return@run
        if (link?.result == CloudflareReturnResult.Failed) {
            mutable.value = mutable.value.copy(notice = "Cloudflare authorization could not finish. Read the current status before trying again.")
        } else if (link?.result == CloudflareReturnResult.Denied) {
            mutable.value = mutable.value.copy(notice = "Cloudflare authorization was cancelled.")
        } else if (started != null && started.expiresAt > now() && status.authorization?.id == started.id && ready(status)) {
            finishAttempt(started.id)
        } else if (started != null && status.authorization?.state != CloudflareAuthorizationState.Exchanging) {
            mutable.value = mutable.value.copy(notice = "Cloudflare authorization was cancelled.")
        }
    }

    suspend fun finish() = run {
        val previouslyRead = mutable.value.status?.authorization?.id ?: return@run
        val status = reload()
        check(ready(status) && status.authorization?.id == previouslyRead)
        finishAttempt(previouslyRead)
    }

    private suspend fun finishAttempt(id: String) {
        authorize(); current()
        check(id != attemptedId)
        attemptedId = id
        mutable.value = mutable.value.copy(canFinish = false)
        complete(id)
        current()
        reload()
    }

    suspend fun verifyOwnership() = run("Domain verification could not finish. Check the connection status, then try Verify with Cloudflare again.") {
        browserAttempt = null
        authorize(); current()
        val status = reload()
        check(status.available && status.connected && !status.revocationPending && !status.nativeDnsActive)
        val ownership = verify()
        current(); reload()
        mutable.value = mutable.value.copy(ownershipVerified = ownership != DnsClaimState.Pending,
            notice = if (ownership == DnsClaimState.Pending)
            "Your Cloudflare connection is saved. Domain verification is waiting for DNS to update. Try Verify with Cloudflare again shortly." else null)
    }

    suspend fun disconnectAccess() = run {
        browserAttempt = null
        authorize(); current()
        disconnect(); current(); reload()
    }

    suspend fun inspectDns() = changeDns(changesRecords = false, action = inspect)
    suspend fun previewNativeDns() = run("DNS copy unavailable. Resolve pending DNS changes, turn off proxying, flattening and DNSSEC, and check that all records are supported. Then review again.") {
        authorize(); current()
        check(mutable.value.status?.nativeDnsActive != true)
        val preview = previewNative()
        current()
        mutable.value = mutable.value.copy(nativePreview = preview)
    }
    suspend fun prepareNativeDns() {
        val preview = mutable.value.nativePreview ?: return
        run("DNS source changed. Review the copy again, or check Domains if a save may have succeeded.") {
            authorize(); current()
            prepareNative(preview)
            current()
            mutable.value = mutable.value.copy(nativePrepared = true)
        }
    }
    suspend fun assignDns(record: CloudflareDnsRecord) = changeDns { assign(record) }
    suspend fun releaseDns(assignmentId: String) = changeDns { release(assignmentId) }
    suspend fun updateDns(assignment: CloudflareDnsAssignment, record: CloudflareDnsRecord) = changeDns { update(assignment, record) }
    suspend fun reconcileDns(assignment: CloudflareDnsAssignment) = changeDns { reconcile(assignment) }
    suspend fun deleteDns(assignment: CloudflareDnsAssignment) = changeDns { delete(assignment) }
    suspend fun createDns(record: CloudflareDnsRecordInput) = changeDns { create(record) }
    suspend fun checkCreation(creation: CloudflareDnsCreation) = changeDns { reconcileCreation(creation) }

    private suspend fun changeDns(changesRecords: Boolean = true, action: suspend () -> CloudflareDnsInspection) = run("DNS is unavailable. Reload saved state to check your access.") {
        authorize(); current()
        val status = reload()
        check(status.available && status.connected && !status.revocationPending && !status.nativeDnsActive && mutable.value.ownershipVerified)
        check(!changesRecords || !status.certificateValidationPending)
        val result = action()
        current()
        mutable.value = mutable.value.copy(inspection = result)
    }
}
