package com.basstok.app

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

internal enum class PhoneCleanupState { Idle, Joining, Failed }

internal class PhoneCallCleanup(
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate),
) {
    companion object {
        val shared by lazy { PhoneCallCleanup() }
    }

    private class Retiring(val controller: AndroidPhoneCallController?, val leave: suspend () -> Unit,
        val joined: suspend () -> Unit, val failed: () -> Unit)
    private var retiring: Retiring? = null
    private val mutableState = MutableStateFlow(PhoneCleanupState.Idle)
    val state = mutableState.asStateFlow()

    suspend fun awaitNativeStop() {
        val controller = retiring?.controller ?: return
        combine(controller.nativeJoined, state) { joined, cleanup -> joined || cleanup == PhoneCleanupState.Failed }.first { it }
        check(controller.nativeJoined.value)
    }

    fun retireSystem(system: PhoneSystemCall) {
        check(retiring == null)
        val pending = Retiring(null, {}, { system.close() }, { system.cleanupFailed() })
        retiring = pending
        join(pending)
    }

    fun retire(controller: AndroidPhoneCallController, leave: suspend () -> Unit, failed: () -> Unit = {}) {
        check(retiring == null)
        val pending = Retiring(controller, leave, {}, failed)
        retiring = pending
        controller.beginClose()
        if (controller.cleanupFailed.value) {
            mutableState.value = PhoneCleanupState.Failed
            pending.failed()
            scope.launch { pending.leave() }
        } else join(pending)
    }

    fun retry() {
        if (mutableState.value != PhoneCleanupState.Failed) return
        retiring?.let(::join)
    }

    private fun join(pending: Retiring) {
        mutableState.value = PhoneCleanupState.Joining
        scope.launch {
            val joined = runCatching { pending.controller?.close(); pending.joined() }.isSuccess
            pending.leave()
            if (joined) {
                retiring = null
                mutableState.value = PhoneCleanupState.Idle
            } else { mutableState.value = PhoneCleanupState.Failed; pending.failed() }
        }
    }
}
