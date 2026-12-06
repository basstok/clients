package com.basstok.app

import android.content.Context
import android.util.Base64
import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.OriginSession
import com.google.android.gms.tasks.Task
import com.google.android.play.core.integrity.IntegrityManagerFactory
import com.google.android.play.core.integrity.StandardIntegrityManager.PrepareIntegrityTokenRequest
import com.google.android.play.core.integrity.StandardIntegrityManager.StandardIntegrityTokenRequest
import java.security.MessageDigest
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock


internal data class NativeAppChallenge(val challenge: String, val expiresAt: Long, val projectNumber: Long) {
    fun requestHash(now: Long = System.currentTimeMillis() / 1000): String {
        require(challenge.matches(Regex("[a-f0-9]{64}")) && expiresAt > now && expiresAt <= now + 330 && projectNumber > 0)
        return Base64.encodeToString(MessageDigest.getInstance("SHA-256").digest(challenge.toByteArray(Charsets.UTF_8)),
            Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
    }
}

fun interface NativeAppAttestation {
    suspend fun token(projectNumber: Long, requestHash: String): String
}

class PlayAppAttestation(context: Context) : NativeAppAttestation {
    private val manager = IntegrityManagerFactory.createStandard(context.applicationContext)

    override suspend fun token(projectNumber: Long, requestHash: String): String {
        val provider = manager.prepareIntegrityToken(PrepareIntegrityTokenRequest.builder()
            .setCloudProjectNumber(projectNumber).build()).resultAwait()
        return provider.request(StandardIntegrityTokenRequest.builder().setRequestHash(requestHash).build()).resultAwait().token()
    }

    private suspend fun <Value> Task<Value>.resultAwait(): Value = suspendCancellableCoroutine { continuation ->
        addOnSuccessListener { if (continuation.isActive) continuation.resume(it) }
        addOnFailureListener { if (continuation.isActive) continuation.resumeWithException(it) }
        addOnCanceledListener { if (continuation.isActive) continuation.resumeWithException(IllegalStateException()) }
    }
}

internal class NativeAppAdmission(private val scope: CoroutineScope, private val attestation: NativeAppAttestation) {
    private var binding: Pair<OriginSession, String>? = null
    private var attempt: Deferred<BasstokApi.SessionState>? = null

    fun cancel() {
        attempt?.cancel()
        attempt = null
        binding = null
    }

    fun select(session: OriginSession?) {
        if (binding?.first != session) cancel()
    }

    suspend fun admit(client: BasstokApi, session: OriginSession, principal: BasstokApi.SessionState,
        current: () -> Boolean): BasstokApi.SessionState {
        if (principal.admitted) return principal
        if (!current()) throw CancellationException()
        val expected = session to principal.memberId
        if (binding == expected) attempt?.let { return if (it.isCompleted) principal else it.await() }
        cancel()
        binding = expected
        val work = scope.async {
            try {
                withTimeout(60_000) {
                    val challenge = client.nativeAppChallenge()
                    if (!current()) throw CancellationException()
                    val token = attestation.token(challenge.projectNumber, challenge.requestHash())
                    currentCoroutineContext().ensureActive()
                    if (!current()) throw CancellationException()
                    require(token.isNotEmpty() && token.length <= 32_768)
                    client.verifyNativeApp(challenge.challenge, token).also {
                        check(it.memberId == principal.memberId && it.admitted)
                    }
                }
            } catch (failure: Exception) {
                currentCoroutineContext().ensureActive()
                if (!current() || failure is CancellationException && failure !is kotlinx.coroutines.TimeoutCancellationException)
                    throw CancellationException()
                withTimeout(15_000) { client.sessionState() }.also { check(it.memberId == principal.memberId) }
            }
        }
        attempt = work
        return work.await()
    }
}

// Used by code-request operations that do not advertise Android proof.
internal fun androidPhoneCodeAuthorization(): Nothing = throw ApiFailure(
    403, "phone_device_unsupported", false, localized("Phone verification is temporarily unavailable."),
)

internal class AndroidPhoneChallenge(
    val challenge: String,
    val registered: Boolean,
    val projectNumber: Long,
    expiresAt: Long,
) {
    init {
        val now = System.currentTimeMillis() / 1000
        require(validAuthenticationToken(challenge) && expiresAt in (now + 1)..(now + 330) && projectNumber > 0)
    }
}

internal class AndroidPhoneDeviceProof(
    val challenge: String,
    val keyId: String,
    val integrityToken: String,
    val signature: String,
    val attestationChain: List<String>?,
)

// Separate from Member admission. The provider token and hardware key prove
// this request; only the independently verified SMS code proves phone control.
internal class AndroidPhoneCodeAuthority(private val attestation: NativeAppAttestation) {
    private val key = AndroidPhoneInstallation()
    private val serialized = Mutex()

    suspend fun <T> withProof(
        request: PhoneCodeRequest,
        stillCurrent: () -> Boolean,
        issueChallenge: suspend (keyId: String?, requestHash: String) -> AndroidPhoneChallenge,
        send: suspend (AndroidPhoneDeviceProof) -> T,
    ): T = serialized.withLock {
        val proof = try {
            withTimeout(60_000) {
                if (!stillCurrent()) throw CancellationException()
                val requestHash = request.requestHash()
                val existingKeyId = withContext(Dispatchers.IO) { key.existingKeyId() }
                if (!stillCurrent()) throw CancellationException()
                val first = issueChallenge(existingKeyId, requestHash)
                if (!stillCurrent()) throw CancellationException()
                val challenge = if (existingKeyId != null && !first.registered) {
                    issueChallenge(null, requestHash)
                } else {
                    first
                }
                if (!stillCurrent()) throw CancellationException()
                val enrollment = if (!challenge.registered) {
                    withContext(Dispatchers.IO) { key.enroll(challenge.challenge) }
                } else null
                val keyId = checkNotNull(enrollment?.keyId ?: existingKeyId)
                val message = androidPhoneProofMessage(challenge.challenge, requestHash, keyId)
                val signature = withContext(Dispatchers.IO) { key.sign(keyId, message) }
                if (!stillCurrent()) throw CancellationException()
                val token = attestation.token(challenge.projectNumber, androidPhoneIntegrityHash(message))
                require(token.isNotBlank() && token.length <= 32_768)
                AndroidPhoneDeviceProof(challenge.challenge, keyId, token, signature, enrollment?.chain)
            }
        } catch (failure: Exception) {
            currentCoroutineContext().ensureActive()
            if (!stillCurrent() || failure is CancellationException &&
                failure !is kotlinx.coroutines.TimeoutCancellationException) throw CancellationException()
            if (failure is ApiFailure) throw failure
            throw ApiFailure(503, "phone_device_unavailable", false, localized("Phone verification is temporarily unavailable."))
        }
        if (!stillCurrent()) throw CancellationException()
        send(proof)
    }
}
