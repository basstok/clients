package com.basstok.app

internal data class PhoneSystemDescriptor(val key: String, val incoming: Boolean, val address: String, val account: String? = null)
internal class PhoneSystemCallbacks(
    val answer: () -> Unit,
    val end: suspend () -> Unit,
    val mute: (Boolean) -> Unit,
)

internal interface PhoneSystemCall {
    suspend fun ready()
    suspend fun answer()
    suspend fun live()
    fun update(state: ForegroundPhoneState)
    suspend fun close()
    fun cleanupFailed()
}
