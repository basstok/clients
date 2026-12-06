package com.basstok.app

import android.Manifest
import android.app.NotificationManager
import android.app.AppOpsManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.dialPreviewedPhone
import com.basstok.app.model.PhonePreview
import com.basstok.app.api.BasstokEndpoint
import com.basstok.app.api.OriginSession
import com.basstok.app.model.*
import com.basstok.app.session.ClientSettings
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import org.json.JSONArray

internal enum class PhoneAvailability { Unavailable, PermissionRequired, Pending, Ready, Failed }

internal class PhoneRuntime private constructor(private val context: Context) {
    companion object {
        @Volatile private var instance: PhoneRuntime? = null
        fun get(context: Context): PhoneRuntime = instance ?: synchronized(this) {
            instance ?: PhoneRuntime(context.applicationContext).also { instance = it }
        }
    }

    private data class Authority(val session: OriginSession, val accountId: String, val memberId: String)
    private data class Capture(val binding: PushBinding, val authority: Authority)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val settings = ClientSettings(context)
    private val preferences = context.getSharedPreferences("basstok-phone-push", Context.MODE_PRIVATE)
    private val registration = Mutex()
    private val admission = Mutex()
    private var registrationJob: Job? = null
    private var reconcileAgain = false
    private var devicePushToken: String? = null
    private var events: Job? = null
    private var generation = 0L
    private var installed = false
    private var selected: Authority? = null
    private var authority: Authority? = null
    private var rebinding = false
    private val shownCalls = linkedMapOf<String, Instant>()
    private var foreground = false
    private val telecom = PhoneTelecom(context, scope)
    private val mutableAvailability = MutableStateFlow(PhoneAvailability.Unavailable)
    val availability = mutableAvailability.asStateFlow()
    private val mutableCallOrigin = MutableStateFlow<String?>(null)
    val callOrigin = mutableCallOrigin.asStateFlow()
    val calls = ForegroundPhoneCalls(scope = scope, systemFactory = { descriptor, callbacks ->
        val captured = requireNotNull(authority)
        check(current(captured) && permitted())
        telecom.open(descriptor.copy(account = captured.session.origin.removePrefix("https://")), pushSessionFingerprint(captured.session.origin, captured.session.token),
            callbacks, { current(captured) && permitted() }, callsCleanup = { PhoneCallCleanup.shared.retry() })
    }, systemController = ::controller)

    private val sessionListener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ ->
        scope.launch { reconcileCallOwner(); retryRegistration() }
    }
    private val permissionListener = AppOpsManager.OnOpChangedListener { _, packageName ->
        if (packageName == context.packageName) scope.launch { refreshPrerequisites() }
    }
    private val notificationListener = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) { refreshPrerequisites() }
    }

    init {
        context.getSharedPreferences("basstok-client", Context.MODE_PRIVATE).registerOnSharedPreferenceChangeListener(sessionListener)
        context.getSystemService(AppOpsManager::class.java).startWatchingMode(
            AppOpsManager.OPSTR_RECORD_AUDIO, context.packageName, permissionListener)
        ContextCompat.registerReceiver(context, notificationListener, IntentFilter().apply {
            addAction(NotificationManager.ACTION_APP_BLOCK_STATE_CHANGED)
            addAction(NotificationManager.ACTION_NOTIFICATION_CHANNEL_BLOCK_STATE_CHANGED)
            addAction(NotificationManager.ACTION_NOTIFICATION_CHANNEL_GROUP_BLOCK_STATE_CHANGED)
        }, ContextCompat.RECEIVER_NOT_EXPORTED)
        scope.launch { calls.state.collect {
            val captured = authority
            val call = it.call
            if (captured != null && call?.direction == PhoneCallDirection.incoming) rememberShown(captured, call)
            reconcileCallOwner()
        } }
        scope.launch { calls.cleanup.state.collect { reconcileCallOwner() } }
    }

    private fun savedBindings() = pushBindings(preferences.getString("bindings", "[]").orEmpty(), PushPurpose.phone_call)

    private suspend fun saveBindings(bindings: List<PushBinding>) {
        val encoded = JSONArray(bindings.map { it.json() }).toString()
        check(pushBindings(encoded, PushPurpose.phone_call) == bindings)
        withContext(Dispatchers.IO) {
            check(preferences.edit().putString("bindings", encoded).commit())
        }
    }

    private fun capture(binding: PushBinding): Capture? {
        if (binding.purpose != PushPurpose.phone_call ||
            runCatching { BasstokEndpoint.normalizeBaseUrl(binding.origin, false) }.getOrNull() != binding.origin) return null
        val session = settings.session(binding.origin, binding.accountId) ?: return null
        if (!binding.restores(session.origin, session.token, session.origin, PushPurpose.phone_call)) return null
        return Capture(binding, Authority(session, binding.accountId, binding.memberId))
    }

    private fun saved(captured: Authority) = settings.session(captured.session.origin, captured.accountId) == captured.session

    private fun current(captured: Capture) = capture(captured.binding) == captured && captured.binding in savedBindings()

    private fun current(captured: Authority) = authority == captured && saved(captured)

    private fun occupied() = calls.state.value.let { it.call != null || it.answering || it.outgoingNumber != null } ||
        calls.cleanup.state.value != PhoneCleanupState.Idle

    private fun callKey(captured: Authority, id: String) = "${pushSessionFingerprint(captured.session.origin, captured.session.token)}:${captured.accountId}:${captured.memberId}:$id"

    private fun rememberShown(captured: Authority, call: PhoneCall) {
        val now = Instant.now()
        shownCalls.entries.removeAll { !it.value.isAfter(now) }
        val key = callKey(captured, call.id)
        if (key in shownCalls) return
        while (shownCalls.size >= 64) shownCalls.remove(shownCalls.keys.first())
        shownCalls[key] = minOf(runCatching { Instant.parse(call.expiresAt) }.getOrDefault(now), now.plusSeconds(45))
    }

    private fun alreadyShown(captured: Authority, id: String) = shownCalls[callKey(captured, id)]?.isAfter(Instant.now()) == true

    fun permitted(): Boolean = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED &&
        (Build.VERSION.SDK_INT < 33 || ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) &&
        context.getSystemService(NotificationManager::class.java).areNotificationsEnabled() && telecom.available()

    fun controller(): AndroidPhoneCallController {
        check(permitted() && authority?.let(::current) == true)
        return AndroidPhoneCallController(TelecomPhoneAudio(context)).also { it.reserveAudio() }
    }

    private fun client(session: OriginSession, timeout: Int = 1500) = BasstokApi(session.origin, admittedSession = session,
        connectTimeoutMillis = timeout, readTimeoutMillis = timeout, onUnauthorized = { rejected ->
            withContext(Dispatchers.Main.immediate) {
                settings.clearSessionIfMatches(rejected.origin, rejected.token)
                reconcileCallOwner()
            }
        })

    fun installSession(session: OriginSession?, accountId: String?, memberId: String?, reconcile: Boolean = true) {
        val next = if (session != null && accountId != null && memberId != null && session.origin.startsWith("https://"))
            Authority(session, accountId, memberId) else null
        if (installed && selected == next) return
        installed = true
        selected = next
        mutableAvailability.value = PhoneAvailability.Unavailable
        generation++
        reconcileCallOwner()
        if (reconcile) retryRegistration()
    }

    private fun reconcileCallOwner() {
        if (rebinding) return
        if (selected?.let(::saved) == false) {
            selected = null
            generation++
            mutableAvailability.value = PhoneAvailability.Unavailable
        }
        if (authority?.let(::saved) == false) bindCallOwner(null)
        if (!occupied() && calls.state.value.error == null) bindCallOwner(selected)
        observeActiveCall()
    }

    private fun bindCallOwner(next: Authority?) {
        if (authority == next) return
        rebinding = true
        try {
            events?.cancel(); events = null
            authority = next
            mutableCallOrigin.value = next?.session?.origin
            calls.clear()
            if (next != null) {
                val api = client(next.session, 5000)
                calls.bind(object : PhoneCallSession {
                    override suspend fun calls(): List<PhoneCall> {
                        check(current(next) && permitted())
                        return api.phoneCalls().filter {
                            it.status != PhoneCallStatus.ringing || this@PhoneRuntime.calls.state.value.call?.id == it.id || !alreadyShown(next, it.id)
                        }
                    }
                    override suspend fun answer(id: String, attempt: UUID): PhoneCallAnswer {
                        check(current(next) && permitted())
                        return api.answerPhoneCall(id, attempt)
                    }
                    override suspend fun start(preview: PhonePreview, attempt: UUID): PhoneCallAnswer {
                        check(current(next) && permitted())
                        return api.dialPreviewedPhone(preview, next.memberId, attempt)
                    }
                    override suspend fun leave(id: String): PhoneCall = api.leavePhoneCall(id)
                })
            }
        } finally { rebinding = false }
    }

    fun start(preview: PhonePreview): Boolean {
        val captured = selected ?: return false
        if (!saved(captured) || !permitted() || occupied()) return false
        bindCallOwner(captured)
        return calls.start(preview, ::controller)
    }

    fun revokeChat(session: OriginSession?, chatId: String) {
        if (session != null && authority?.session == session) calls.revokeChat(chatId)
    }

    fun setForeground(value: Boolean) {
        foreground = value
        refreshPrerequisites()
        observeActiveCall()
    }

    fun signal() {
        reconcileCallOwner()
        if (authority?.let(::current) == true && permitted()) calls.signal() else calls.invalidate()
    }

    private fun refreshPrerequisites() {
        if (!permitted()) calls.invalidate()
        retryRegistration()
    }

    private fun observeActiveCall() {
        val active = calls.state.value.call != null || calls.state.value.answering
        if ((foreground && selected == authority) || !active) { events?.cancel(); events = null; return }
        if (events?.isActive == true) return
        val captured = authority ?: return
        val api = client(captured.session)
        events = scope.launch {
            var cursor: String? = null
            var failures = 0
            while (current(captured) && (!foreground || selected != captured) &&
                (calls.state.value.call != null || calls.state.value.answering)) {
                try {
                    api.foregroundEvents(memberId = captured.memberId, cursor = cursor) { signal ->
                        withContext(Dispatchers.Main.immediate) {
                            if (!current(captured)) return@withContext
                            if (!permitted()) { calls.invalidate(); return@withContext }
                            cursor = signal.cursor ?: cursor
                            when (signal.type) {
                                "ready", "reset", "phone-call" -> calls.signal()
                                "authentication-expired" -> {
                                    settings.clearSessionIfMatches(captured.session.origin, captured.session.token)
                                    reconcileCallOwner()
                                }
                                "access-revoked", "resource-unavailable" -> calls.invalidate()
                            }
                        }
                    }
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { }
                if (++failures >= 3) { if (current(captured)) calls.invalidate(); break }
                delay(1000L shl failures)
            }
        }
    }

    fun retryRegistration() {
        if (registrationJob?.isActive == true) { reconcileAgain = true; return }
        registrationJob = scope.launch {
            do {
                reconcileAgain = false
                reconcileRegistration()
            } while (reconcileAgain)
        }
    }

    suspend fun reconcileRegistration(refreshedToken: String? = null) = withContext(Dispatchers.Main.immediate) {
        if (refreshedToken != null) {
            require(refreshedToken.length in 1..4096)
            devicePushToken = refreshedToken
        }
        withTimeoutOrNull(20000) { registration.withLock {
            val epoch = generation
            fun status(value: PhoneAvailability, captured: Capture? = null) {
                if (epoch == generation && (captured == null || captured.authority == selected)) mutableAvailability.value = value
            }
            try {
                val retained = savedBindings().filter { capture(it) != null }.toMutableList()
                selected?.takeIf(::saved)?.let { current ->
                    val fingerprint = pushSessionFingerprint(current.session.origin, current.session.token)
                    val binding = retained.firstOrNull { it.origin == current.session.origin && it.sessionFingerprint == fingerprint &&
                        it.accountId == current.accountId && it.memberId == current.memberId }
                        ?: PushBinding(current.session.origin, fingerprint, current.accountId, current.memberId,
                            UUID.randomUUID().toString(), PushPurpose.phone_call)
                    retained.removeAll { it.origin == current.session.origin }
                    retained.add(0, binding)
                }
                saveBindings(retained)
                if (retained.isEmpty()) { status(PhoneAvailability.Unavailable); return@withLock }
                if (!BuildConfig.FIREBASE_CONFIGURED) { status(PhoneAvailability.Unavailable); return@withLock }
                val allowed = permitted()
                status(if (allowed) PhoneAvailability.Pending else PhoneAvailability.PermissionRequired)
                val token = if (allowed) devicePushToken ?: withTimeout(3000) { ActivityPushRuntime.registrationToken() }
                    .also { if (devicePushToken == null) devicePushToken = it } else null
                val slots = Semaphore(4)
                coroutineScope {
                    retained.mapNotNull(::capture).forEach { captured -> launch { slots.withPermit {
                        try { withTimeout(5000) {
                            if (!current(captured)) return@withTimeout
                            val api = client(captured.authority.session)
                            if (api.context() != captured.binding.accountId) {
                                status(PhoneAvailability.Failed, captured); return@withTimeout
                            }
                            if (!current(captured)) return@withTimeout
                            if (api.sessionMember() != captured.binding.memberId) {
                                status(PhoneAvailability.Failed, captured); return@withTimeout
                            }
                            if (!current(captured)) return@withTimeout
                            if (token == null || !permitted()) {
                                api.deletePush(captured.binding.registrationId)
                                status(PhoneAvailability.PermissionRequired, captured)
                                return@withTimeout
                            }
                            if (devicePushToken != token) return@withTimeout
                            api.registerPush(captured.binding.registrationId, token, PushPurpose.phone_call)
                            if (current(captured) && permitted() && devicePushToken == token) status(PhoneAvailability.Ready, captured)
                            else api.deletePush(captured.binding.registrationId)
                        } } catch (cancelled: CancellationException) {
                            status(PhoneAvailability.Failed, captured)
                            if (!currentCoroutineContext().isActive) throw cancelled
                        } catch (_: Exception) { status(PhoneAvailability.Failed, captured) }
                    } } }
                }
            } catch (cancelled: CancellationException) {
                status(PhoneAvailability.Failed)
                if (!currentCoroutineContext().isActive) throw cancelled
            } catch (_: Exception) { status(PhoneAvailability.Failed) }
        } }
    }

    suspend fun receive(data: Map<String, String>) = withContext(Dispatchers.Main.immediate) {
        withTimeoutOrNull(8000) { admission.withLock {
            val hint = PhonePushReference.parse(data) ?: return@withLock
            if (!BuildConfig.FIREBASE_CONFIGURED || !hint.current(Instant.now()) || !permitted()) return@withLock
            val captured = savedBindings().filter(hint::matches).singleOrNull()?.let(::capture) ?: return@withLock
            val owner = captured.authority
            val shown = calls.state.value.call
            if (occupied()) {
                if (current(owner) && shown?.id == hint.callId) calls.systemReady()
                return@withLock
            }
            if (alreadyShown(owner, hint.callId)) return@withLock
            fun stillCurrent() = current(captured) && permitted()
            val api = client(owner.session)
            val call = withTimeout(3000) {
                authorizedPhonePush(hint, captured.binding, ::stillCurrent, Instant::now, api::context, api::sessionMember,
                    api::pushRegistrations, api::phoneCall)
            } ?: return@withLock
            if (!stillCurrent() || occupied()) return@withLock
            bindCallOwner(owner)
            calls.present(call)
            if (calls.state.value.call?.id != call.id) return@withLock
            rememberShown(owner, call)
            try { calls.systemReady() }
            catch (failure: Exception) { calls.dismiss(call.id); throw failure }
        } }
    }

    fun notificationAction(key: String, id: String, fingerprint: String, action: String) {
        telecom.action(key, id, fingerprint, action)
    }
}
