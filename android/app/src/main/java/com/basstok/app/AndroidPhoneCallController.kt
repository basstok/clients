package com.basstok.app

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import androidx.core.content.ContextCompat
import com.basstok.app.model.PhoneCallAnswer
import com.basstok.app.model.PhoneCallStatus
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal interface PhoneAudioFocus {
    fun acquire(lost: () -> Unit)
    fun release()
}

internal class TelecomPhoneAudio(private val context: Context) : PhoneAudioFocus {
    override fun acquire(lost: () -> Unit) {
        check(ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
    }
    override fun release() = Unit
}


internal class AndroidPhoneCallController(
    private val audio: PhoneAudioFocus,
    private val endpoint: PhoneEndpoint = JniPhoneEndpoint(),
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate),
    private val endpointDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private val mutex = Mutex()
    private var lease: CallAudioOwnership.Lease? = null
    @Volatile private var closing = false
    private var started = false
    private var cleaned = false
    var beforeRelease: suspend () -> Unit = {}
    private val mutableEvent = MutableStateFlow<PhoneEndpointEvent?>(null)
    val event = mutableEvent.asStateFlow()
    private val mutableCleanupFailed = MutableStateFlow(false)
    val cleanupFailed = mutableCleanupFailed.asStateFlow()
    private val mutableNativeJoined = MutableStateFlow(false)
    val nativeJoined = mutableNativeJoined.asStateFlow()

    fun reserveAudio() {
        check(!started && !closing && lease == null)
        lease = CallAudioOwnership.acquire()
    }

    suspend fun connect(admit: suspend () -> PhoneCallAnswer) = mutex.withLock {
        check(!started && !closing)
        started = true
        try {
            if (lease == null) lease = CallAudioOwnership.acquire()
            audio.acquire(::closeWithoutWaiting)
            check(!closing)
            val answer = admit()
            check(!closing && answer.call.status == PhoneCallStatus.connecting)
            require(answer.registrarUri.startsWith("sips:") && answer.answerToken.isNotEmpty())
            withContext(NonCancellable + endpointDispatcher) {
                endpoint.start(answer) { next ->
                    scope.launch {
                        if (!closing) mutableEvent.value = next
                        if (next.state == PhoneEndpointState.Ended) closeWithoutWaiting()
                    }
                }
            }
            check(!closing)
        } catch (failure: Throwable) {
            closing = true
            try { cleanup() }
            catch (cleanupFailure: Throwable) { failure.addSuppressed(cleanupFailure) }
            throw failure
        }
    }

    suspend fun mute(muted: Boolean) = mutex.withLock {
        check(started && !closing)
        withContext(NonCancellable + endpointDispatcher) { endpoint.mute(muted) }
    }

    suspend fun close() {
        beginClose()
        withContext(NonCancellable) { mutex.withLock { cleanup() } }
    }

    fun beginClose() { closing = true }

    fun closeWithoutWaiting() {
        if (closing) return
        beginClose()
        scope.launch { runCatching { close() } }
    }

    private suspend fun cleanup() = withContext(NonCancellable) {
        if (cleaned) return@withContext
        try {
            withContext(endpointDispatcher) { endpoint.close() }
            mutableNativeJoined.value = true
            beforeRelease()
            audio.release()
        } catch (failure: Throwable) {
            mutableCleanupFailed.value = true
            throw failure
        }
        lease?.close()
        lease = null
        cleaned = true
        mutableCleanupFailed.value = false
        if (mutableEvent.value?.state != PhoneEndpointState.Ended)
            mutableEvent.value = PhoneEndpointEvent(PhoneEndpointState.Ended, PhoneEndpointReason.Owner, 0, false)
        scope.cancel()
    }
}
