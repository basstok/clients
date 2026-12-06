package com.basstok.app

import com.basstok.app.model.PhoneCallAnswer
import com.basstok.app.model.PhoneEndpointRole
import java.net.InetAddress

internal enum class PhoneEndpointState { Connecting, Registered, Ringing, Answering, Live, Ended }

internal enum class PhoneEndpointReason { None, Owner, Remote, Timeout, Transport, Protocol, Authentication, Audio, Media }
internal data class PhoneEndpointEvent(
    val state: PhoneEndpointState, val reason: PhoneEndpointReason, val error: Int, val muted: Boolean,
) {
    val failureMessage: String? get() = if (state == PhoneEndpointState.Ended && reason == PhoneEndpointReason.Media)
        "Your calling account could not establish secure audio. Check its security settings." else null
}

internal interface PhoneEndpoint {
    fun start(answer: PhoneCallAnswer, event: (PhoneEndpointEvent) -> Unit)
    fun mute(muted: Boolean)
    fun close()
}

internal class JniPhoneEndpoint(
    private val resolvePeer: (String) -> String = { requireNotNull(InetAddress.getByName(it).hostAddress) },
) : PhoneEndpoint {
    private var handle = 0L
    @Volatile private var listener: ((PhoneEndpointEvent) -> Unit)? = null

    @Synchronized override fun start(answer: PhoneCallAnswer, event: (PhoneEndpointEvent) -> Unit) {
        check(handle == 0L)
        require(answer.registrarUri.length < 320)
        require(answer.call.id.matches(Regex("[a-f0-9]{64}")))
        require(answer.answerToken.matches(Regex("[a-f0-9]{64}")))
        System.loadLibrary("basstok_phone")
        listener = event
        val host = Regex("sips:([a-z0-9.-]+):([1-9][0-9]{0,4})").matchEntire(answer.registrarUri)
            ?.groupValues?.get(1) ?: error("Invalid phone registrar")
        val address = resolvePeer(host)
        val outgoing = answer.endpointRole == PhoneEndpointRole.caller
        val timeout = answer.setupTimeoutMillis()
        handle = create(answer.call.id, answer.registrarUri, answer.answerToken, answer.tlsCertificatePem, address, outgoing, timeout.toInt())
        check(handle != 0L) { "Phone endpoint could not start" }
        if (!outgoing) check(nativeAnswer(handle) == 0) { "Phone endpoint could not answer" }
    }

    @Synchronized override fun mute(muted: Boolean) {
        check(handle != 0L && mute(handle, muted) == 0) { "Phone mute failed" }
    }

    @Synchronized override fun close() {
        if (handle != 0L) {
            check(destroy(handle) == 0) { "Phone endpoint cleanup failed" }
            handle = 0L
        }
        listener = null
    }

    private fun onNativeEvent(state: Int, reason: Int, error: Int, muted: Boolean) {
        listener?.invoke(PhoneEndpointEvent(PhoneEndpointState.entries[state], PhoneEndpointReason.entries[reason], error, muted))
    }

    private external fun create(callId: String, registrar: String, token: String, certificate: String, address: String,
        outgoing: Boolean, setupTimeoutMillis: Int): Long
    private external fun nativeAnswer(handle: Long): Int
    private external fun mute(handle: Long, muted: Boolean): Int
    private external fun destroy(handle: Long): Int
}
