package com.basstok.app



import com.basstok.app.api.callerIdUnavailable
import com.basstok.app.model.PhoneCall
import com.basstok.app.model.PhoneCallAnswer
import com.basstok.app.model.PhoneCallStatus
import com.basstok.app.model.PhoneCallDirection
import com.basstok.app.model.PhoneCallEndReason
import com.basstok.app.model.PhoneEndpointRole
import com.basstok.app.model.PhonePreview
import com.basstok.app.model.PhoneSelection
import java.util.UUID
import java.time.Instant
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

internal interface PhoneCallSession {
    suspend fun calls(): List<PhoneCall>
    suspend fun answer(id: String, attempt: UUID): PhoneCallAnswer
    suspend fun start(preview: PhonePreview, attempt: UUID): PhoneCallAnswer
    suspend fun leave(id: String): PhoneCall
}

internal data class ForegroundPhoneState(
    val call: PhoneCall? = null,
    val answering: Boolean = false,
    val live: Boolean = false,
    val muted: Boolean = false,
    val error: String? = null,
    val outgoingNumber: String? = null,
    val attemptId: UUID? = null,
)

internal class ForegroundPhoneCalls(
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate),
    val cleanup: PhoneCallCleanup = PhoneCallCleanup.shared,
    private val now: () -> Long = System::currentTimeMillis,
    private val elapsed: () -> Long = { System.nanoTime() / 1_000_000 },
    private val systemFactory: ((PhoneSystemDescriptor, PhoneSystemCallbacks) -> PhoneSystemCall)? = null,
    private val systemController: (() -> AndroidPhoneCallController)? = null,
) {
    private class Attempt(
        val session: PhoneCallSession, var id: String?, val chatId: String?,
        val direction: PhoneCallDirection, val controller: AndroidPhoneCallController,
        val waitsForServerLive: Boolean = chatId == null,
    ) {
        val answerId = UUID.randomUUID()
        var won = false
        var left = false
        var observer: Job? = null
        var cleanupObserver: Job? = null
        var connectionJob: Job? = null
        var connecting = true
        var muted = false
        var endpointLive = false
        var promoting = false
        var deadline = 0L
        var terminal: PhoneCall? = null
        val terminals = mutableMapOf<String, PhoneCall>()
    }

    private val mutableState = MutableStateFlow(ForegroundPhoneState())
    val state = mutableState.asStateFlow()
    private var session: PhoneCallSession? = null
    private var generation = 0L
    private var revision = 0L
    private var read: Job? = null
    private var attempt: Attempt? = null
    private var expiry: Job? = null
    private var setupExpiry: Job? = null
    private var ringLimit = 0L
    private var ringDeadline: Long? = null
    private val dismissed = linkedSetOf<String>()
    private var system: PhoneSystemCall? = null
    private var systemKey: String? = null
    private var systemMuted = false
    private var noticeAttempt: UUID? = null

    init {
        scope.launch { state.collect { next ->
            try { system?.update(next) }
            catch (_: Exception) { finish() }
        } }
    }

    suspend fun systemReady() { system?.ready() }

    fun present(call: PhoneCall) {
        if (call.direction != PhoneCallDirection.incoming || call.status != PhoneCallStatus.ringing ||
            call.id in dismissed || attempt != null || mutableState.value.call != null ||
            session == null || cleanup.state.value != PhoneCleanupState.Idle) return
        ringLimit = elapsed() + 45_000
        mutableState.value = ForegroundPhoneState(call = call)
        scheduleExpiry(call)
        if (mutableState.value.call != null) openSystem(true, call.remoteAddress)
    }

    private fun openSystem(incoming: Boolean, address: String) {
        val factory = systemFactory ?: return
        val key = UUID.randomUUID().toString()
        val failureMessage = if (incoming) "Couldn’t connect this call. Try again when another call arrives."
            else "Couldn’t connect this call. Check the number and try again."
        systemKey = key
        systemMuted = false
        try {
            system = factory(PhoneSystemDescriptor(key, incoming, address), PhoneSystemCallbacks(
                answer = {
                    if (systemKey == key && attempt == null) {
                        val shown = requireNotNull(mutableState.value.call)
                        check(answer(shown.id, requireNotNull(systemController)))
                    }
                },
                end = {
                    if (systemKey == key) finish()
                    withTimeout(4000) { cleanup.awaitNativeStop() }
                },
                mute = { muted -> if (systemKey == key) { systemMuted = muted; setMuted(muted) } },
            ))
            system?.update(mutableState.value)
            scope.launch {
                try { system?.takeIf { systemKey == key }?.ready() }
                catch (_: Exception) { if (systemKey == key) finish(failureMessage) }
            }
        } catch (_: Exception) { finish(failureMessage) }
    }

    fun bind(value: PhoneCallSession?) {
        if (session === value) return
        clear()
        session = value
    }

    fun clear() {
        invalidate()
        session = null
        dismissed.clear()
    }

    fun invalidate() {
        generation++
        read?.cancel()
        read = null
        finish()
        noticeAttempt = null
        mutableState.value = ForegroundPhoneState()
    }

    fun signal() {
        val client = session ?: return
        revision++
        if (read?.isActive == true) return
        val epoch = generation
        read = scope.launch {
            do {
                val requested = revision
                val calls = try { client.calls().also { require(it.size <= 16) } }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) {
                    if (epoch == generation) finish()
                    return@launch
                }
                if (epoch != generation) return@launch
                if (requested == revision) reconcile(calls)
            } while (requested != revision)
        }
    }

    private fun reconcile(calls: List<PhoneCall>) {
        attempt?.takeIf { it.id == null }?.let { pending ->
            calls.filter { it.status == PhoneCallStatus.ended }.forEach { pending.terminals.putIfAbsent(it.id, it) }
            if (pending.terminals.size > 128) finish()
        }
        val shown = mutableState.value.call
        if (shown != null) {
            val current = calls.firstOrNull { it.id == shown.id }?.takeIf {
                it.chatId == shown.chatId && it.direction == shown.direction && it.remoteAddress == shown.remoteAddress
            }
            if (current == null || current.status == PhoneCallStatus.ended ||
                (current.status != PhoneCallStatus.ringing && attempt == null)) {
                current?.takeIf { it.status == PhoneCallStatus.ended }?.let { attempt?.terminal = it }
                finish(current?.failureMessage())
            } else {
                mutableState.value = mutableState.value.copy(call = current)
                attempt?.let { pending ->
                    scheduleSetupExpiry(pending, current)
                    reconcileConnection(pending)
                } ?: scheduleExpiry(current)
            }
        }
        if (mutableState.value.call == null && attempt == null) {
            val incoming = calls.firstOrNull {
                it.direction == PhoneCallDirection.incoming && it.status == PhoneCallStatus.ringing && it.id !in dismissed
            }
            if (incoming != null) {
                present(incoming)
            }
        }
    }

    private fun cancelExpiry() {
        expiry?.cancel()
        expiry = null
        ringDeadline = null
    }

    private fun scheduleExpiry(call: PhoneCall) {
        if (attempt != null || call.status != PhoneCallStatus.ringing) {
            cancelExpiry()
            return
        }
        val remaining = runCatching {
            (Instant.parse(call.expiresAt).toEpochMilli() - now()).coerceIn(0, 45_000)
        }.getOrDefault(0)
        val deadline = minOf(ringLimit, elapsed() + remaining)
        if (deadline == ringDeadline) return
        cancelExpiry()
        if (deadline <= elapsed()) { finish(); return }
        ringDeadline = deadline
        val epoch = generation
        expiry = scope.launch {
            delay((deadline - elapsed()).coerceAtLeast(0))
            if (epoch == generation && mutableState.value.call?.id == call.id && attempt == null) finish()
        }
    }

    fun answer(id: String, createController: () -> AndroidPhoneCallController): Boolean {
        val client = session ?: return false
        val shown = mutableState.value.call ?: return false
        if (shown.id != id || shown.direction != PhoneCallDirection.incoming ||
            shown.status != PhoneCallStatus.ringing || attempt != null ||
            cleanup.state.value != PhoneCleanupState.Idle) return false
        if (ringDeadline?.let { it <= elapsed() } != false) { finish(); return false }
        val controller = try { createController() } catch (_: Exception) { finish(); return false }
        val pending = Attempt(client, id, shown.chatId, PhoneCallDirection.incoming, controller)
        begin(pending) { client.answer(id, pending.answerId) }
        return true
    }

    fun start(preview: PhonePreview, createController: () -> AndroidPhoneCallController): Boolean {
        val number = preview.number
        val client = session ?: return false
        if (!preview.available || attempt != null || mutableState.value.call != null ||
            cleanup.state.value != PhoneCleanupState.Idle) return false
        val controller = try { createController() } catch (_: Exception) { return false }
        val pending = Attempt(client, null, null, PhoneCallDirection.outgoing, controller,
            waitsForServerLive = preview.selection == PhoneSelection.Managed)
        attempt = pending
        mutableState.value = ForegroundPhoneState(outgoingNumber = number)
        openSystem(false, number)
        if (systemFactory != null && system == null) return false
        begin(pending) {
            client.start(preview, pending.answerId).also {
                require(it.call.remoteAddress == number)
                require(preview.selection != PhoneSelection.Managed || it.endpointRole == PhoneEndpointRole.callee)
            }
        }
        return true
    }

    private fun scheduleSetupExpiry(pending: Attempt, call: PhoneCall? = null) {
        if (attempt !== pending || mutableState.value.live) return
        if (call != null) {
            val remaining = runCatching { Instant.parse(call.expiresAt).toEpochMilli() - now() }.getOrDefault(0)
            pending.deadline = minOf(pending.deadline, elapsed() + remaining.coerceAtLeast(0))
        }
        setupExpiry?.cancel()
        if (pending.deadline <= elapsed()) { finish(); return }
        setupExpiry = scope.launch {
            delay((pending.deadline - elapsed()).coerceAtLeast(0))
            if (attempt === pending) finish()
        }
    }

    private fun reconcileConnection(pending: Attempt) {
        val current = mutableState.value.call ?: return
        if (attempt !== pending || !pending.won || !pending.endpointLive || pending.promoting || mutableState.value.live ||
            (pending.waitsForServerLive && current.status != PhoneCallStatus.live)) return
        pending.promoting = true
        val ownedSystem = system
        pending.connectionJob = scope.launch {
            try {
                if (attempt !== pending) return@launch
                ownedSystem?.live()
                if (attempt !== pending) return@launch
                pending.controller.mute(pending.muted)
                if (attempt === pending) {
                    setupExpiry?.cancel(); setupExpiry = null
                    mutableState.value = mutableState.value.copy(live = true, muted = pending.muted)
                }
            } catch (_: Exception) { if (attempt === pending) finish() }
        }
    }

    private fun begin(pending: Attempt, admit: suspend () -> PhoneCallAnswer) {
        val controller = pending.controller
        val ownedSystem = system
        controller.beforeRelease = { ownedSystem?.close() }
        pending.muted = systemMuted
        attempt = pending
        noticeAttempt = null
        cancelExpiry()
        pending.deadline = elapsed() + if (pending.waitsForServerLive || pending.direction == PhoneCallDirection.incoming) 90_000 else 45_000
        scheduleSetupExpiry(pending, mutableState.value.call)
        if (attempt !== pending) return
        mutableState.value = mutableState.value.copy(answering = true, attemptId = pending.answerId)
        pending.observer = scope.launch {
            controller.event.collect { event ->
                if (attempt !== pending) return@collect
                when (event?.state) {
                    PhoneEndpointState.Ended -> if (!pending.connecting) finish()
                    PhoneEndpointState.Live -> {
                        pending.endpointLive = true
                        reconcileConnection(pending)
                    }
                    else -> Unit
                }
            }
        }
        pending.cleanupObserver = scope.launch {
            controller.cleanupFailed.collect { failed ->
                if (failed && attempt === pending) finish()
            }
        }
        scope.launch {
            try {
                controller.connect {
                    withContext(NonCancellable) {
                        ownedSystem?.ready()
                        if (pending.direction == PhoneCallDirection.incoming) ownedSystem?.answer()
                        if (attempt !== pending) throw CancellationException()
                        val result = admit()
                        require(pending.id == null || result.call.id == pending.id)
                        require(result.call.chatId == pending.chatId && result.call.direction == pending.direction)
                        pending.id = result.call.id
                        pending.won = true
                        if (attempt !== pending) {
                            leave(pending)
                            throw CancellationException()
                        }
                        if (result.call.status == PhoneCallStatus.ended || result.call.id in pending.terminals) {
                            pending.terminal = pending.terminals[result.call.id] ?: result.call
                            finish(pending.terminal?.failureMessage())
                            leave(pending)
                            throw CancellationException()
                        }
                        mutableState.value = mutableState.value.copy(call = result.call)
                        scheduleSetupExpiry(pending, result.call)
                        if (attempt !== pending) throw CancellationException()
                        if (pending.direction == PhoneCallDirection.outgoing) signal()
                        result
                    }
                }
            } catch (failure: Exception) {
                if (attempt === pending) {
                    val rejectedCallerId = pending.direction == PhoneCallDirection.outgoing && failure.callerIdUnavailable()
                    finish(if (rejectedCallerId) "The selected caller ID is unavailable for this destination."
                        else if (pending.direction == PhoneCallDirection.outgoing)
                            "Couldn’t connect this call. Check the number and try again."
                        else "Couldn’t connect this call. Try again when another call arrives.",
                        exactAdmissionError = rejectedCallerId)
                } else leave(pending)
            } finally {
                pending.connecting = false
                if (attempt === pending && controller.event.value?.state == PhoneEndpointState.Ended) finish()
            }
        }
    }

    fun dismiss(id: String) {
        if (mutableState.value.call?.id == id) finish()
    }

    fun cancelAttempt(id: UUID) {
        if (attempt?.answerId == id) finish()
    }

    fun revokeChat(chatId: String) {
        if (attempt?.chatId == chatId || mutableState.value.call?.chatId == chatId) finish()
    }

    fun mute(id: String) {
        if (attempt?.id != id) return
        setMuted(!mutableState.value.muted)
    }

    private fun setMuted(muted: Boolean) {
        val pending = attempt ?: return
        pending.muted = muted
        if (!mutableState.value.live) return
        scope.launch {
            try {
                pending.controller.mute(muted)
                if (attempt === pending) mutableState.value = mutableState.value.copy(muted = muted)
            } catch (_: Exception) { if (attempt === pending) finish() }
        }
    }

    fun dismissError() { noticeAttempt = null; mutableState.value = mutableState.value.copy(error = null) }

    private fun finish(error: String? = null, exactAdmissionError: Boolean = false) {
        cancelExpiry()
        setupExpiry?.cancel(); setupExpiry = null
        mutableState.value.call?.id?.let {
            if (dismissed.size == 128) dismissed.remove(dismissed.first())
            dismissed.add(it)
        }
        val pending = attempt
        val ownedSystem = system
        system = null
        systemKey = null
        attempt = null
        noticeAttempt = pending?.answerId
        mutableState.value = ForegroundPhoneState(error = if (exactAdmissionError) error else
            pending?.terminal?.failureMessage() ?: pending?.controller?.event?.value?.failureMessage ?: error)
        if (pending != null) {
            pending.controller.beforeRelease = { ownedSystem?.close() }
            pending.observer?.cancel()
            pending.cleanupObserver?.cancel()
            pending.connectionJob?.cancel()
            cleanup.retire(pending.controller, { leave(pending) }, { ownedSystem?.cleanupFailed() })
        } else if (ownedSystem != null) {
            cleanup.retireSystem(ownedSystem)
        }
    }

    private suspend fun leave(pending: Attempt) {
        if (!pending.won || pending.left) return
        val id = pending.id ?: return
        pending.left = true
        val result = withContext(NonCancellable) { runCatching { pending.session.leave(id) }.getOrNull() } ?: return
        if (result.id != id || result.chatId != pending.chatId || result.direction != pending.direction ||
            result.status != PhoneCallStatus.ended || noticeAttempt != pending.answerId) return
        if (pending.terminal == null) pending.terminal = result
        pending.terminal?.failureMessage()?.let { mutableState.value = mutableState.value.copy(error = it) }
    }
}

private fun PhoneCall.failureMessage(): String? {
    if (status != PhoneCallStatus.ended || direction != PhoneCallDirection.outgoing) return null
    return when (endedReason) {
        PhoneCallEndReason.insufficient_credit -> "Not enough calling credit."
        PhoneCallEndReason.destination_unavailable -> "Calling isn’t available for this number."
        else -> null
    }
}
