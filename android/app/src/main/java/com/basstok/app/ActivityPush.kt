package com.basstok.app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.BasstokEndpoint
import com.basstok.app.api.OriginSession
import com.basstok.app.model.*
import com.basstok.app.session.ClientSettings
import com.google.firebase.messaging.FirebaseMessaging
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.util.UUID
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import org.json.JSONArray


internal enum class ActivityPushAvailability { Unavailable, PermissionRequired, Pending, Ready, Failed }

internal object ActivityPushRuntime {
    private const val channelId = "activity"
    private const val tapAction = "com.basstok.app.ACTIVITY_PUSH"
    private val lock = Any()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val registration = Mutex()
    private var registrationJob: Job? = null
    private var reconcileAgain = false
    private var installed = false
    private var authority: Authority? = null
    private var generation = 0L
    private var sessionListener: android.content.SharedPreferences.OnSharedPreferenceChangeListener? = null
    private val mutableAvailability = MutableStateFlow(ActivityPushAvailability.Unavailable)
    val availability = mutableAvailability.asStateFlow()

    private data class Authority(val session: OriginSession, val accountId: String, val memberId: String)
    private class Capture(val binding: PushBinding, val session: OriginSession)

    private fun preferences(context: Context) = context.getSharedPreferences("basstok-activity-push", Context.MODE_PRIVATE)
    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

    fun permitted(context: Context): Boolean = manager(context).areNotificationsEnabled() &&
        (Build.VERSION.SDK_INT < 33 || ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) &&
        manager(context).getNotificationChannel(channelId)?.importance != NotificationManager.IMPORTANCE_NONE

    fun createChannel(context: Context) {
        manager(context).createNotificationChannel(NotificationChannel(channelId, localized("Activity notifications"), NotificationManager.IMPORTANCE_DEFAULT))
    }

    fun installSession(context: Context, session: OriginSession?, accountId: String?, memberId: String?) {
        val next = if (session != null && accountId != null && memberId != null) Authority(session, accountId, memberId) else null
        synchronized(lock) {
            if (installed && authority == next) return
            installed = true
            authority = next
            generation++
            registrationJob?.cancel()
            mutableAvailability.value = if (next == null) ActivityPushAvailability.Unavailable else ActivityPushAvailability.Pending
            startReconciliation(context.applicationContext)
        }
    }

    fun retry(context: Context) {
        synchronized(lock) {
            if (registrationJob?.isActive == true) { reconcileAgain = true; return }
            startReconciliation(context.applicationContext)
        }
    }

    private fun startReconciliation(context: Context) {
        reconcileAgain = false
        registrationJob = scope.launch {
            do {
                synchronized(lock) { reconcileAgain = false }
                reconcile(context)
            } while (synchronized(lock) {
                if (reconcileAgain) true else { registrationJob = null; false }
            })
        }
    }

    private fun client(context: Context, session: OriginSession) = BasstokApi(session.origin, admittedSession = session,
        connectTimeoutMillis = 1500, readTimeoutMillis = 1500, onUnauthorized = { rejected ->
            ClientSettings(context).clearSessionIfMatches(rejected.origin, rejected.token)
        })

    private fun savedBindings(context: Context) = pushBindings(preferences(context).getString("bindings", "[]").orEmpty())

    private fun saveBindings(context: Context, bindings: List<PushBinding>) {
        val encoded = JSONArray(bindings.map { it.json() }).toString()
        check(pushBindings(encoded) == bindings)
        check(preferences(context).edit().putString("bindings", encoded).commit())
    }

    private fun savedSession(context: Context, binding: PushBinding): OriginSession? {
        if (runCatching { BasstokEndpoint.normalizeBaseUrl(binding.origin, BuildConfig.DEBUG) }.getOrNull() != binding.origin) return null
        return ClientSettings(context).session(binding.origin, binding.accountId)?.takeIf {
            binding.sessionFingerprint == pushSessionFingerprint(it.origin, it.token)
        }
    }

    private fun current(context: Context, capture: Capture): Boolean = synchronized(lock) {
        savedSession(context, capture.binding) == capture.session && capture.binding in savedBindings(context)
    }

    private fun capture(context: Context, reference: ActivityPushReference, registrationId: String? = null): Capture? = synchronized(lock) {
        savedBindings(context).asSequence().filter {
            it.accepts(reference) && (registrationId == null || it.registrationId == registrationId)
        }.mapNotNull { binding -> savedSession(context, binding)?.let { Capture(binding, it) } }.firstOrNull()
    }

    internal fun acceptsDestination(context: Context, destination: ActivityPushDestination): Boolean = synchronized(lock) {
        val binding = destination.binding
        savedSession(context, binding) != null && binding in savedBindings(context)
    }

    suspend fun reconcile(context: Context) {
        withTimeoutOrNull(20000) { registration.withLock { reconcileLocked(context) } }
    }

    private suspend fun reconcileLocked(context: Context) {
        val admittedGeneration = synchronized(lock) { generation }
        fun status(value: ActivityPushAvailability, binding: PushBinding? = null) = synchronized(lock) {
            if (generation == admittedGeneration && (binding == null || authority?.let {
                it.session.origin == binding.origin && it.accountId == binding.accountId && it.memberId == binding.memberId
            } == true)) mutableAvailability.value = value
        }
        try {
            createChannel(context)
            val captures = synchronized(lock) {
                if (sessionListener == null) {
                    sessionListener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> retry(context.applicationContext) }
                    context.getSharedPreferences("basstok-client", Context.MODE_PRIVATE).registerOnSharedPreferenceChangeListener(sessionListener)
                }
                val retained = savedBindings(context).filter { savedSession(context, it) != null }.toMutableList()
                authority?.let { selected ->
                    val fingerprint = pushSessionFingerprint(selected.session.origin, selected.session.token)
                    if (ClientSettings(context).session(selected.session.origin, selected.accountId) == selected.session) {
                        val binding = retained.firstOrNull { it.origin == selected.session.origin && it.sessionFingerprint == fingerprint &&
                            it.accountId == selected.accountId && it.memberId == selected.memberId }
                            ?: PushBinding(selected.session.origin, fingerprint, selected.accountId, selected.memberId, UUID.randomUUID().toString())
                        retained.removeAll { it.origin == selected.session.origin }
                        retained.add(0, binding)
                    }
                }
                saveBindings(context, retained)
                manager(context).activeNotifications.filter { posted ->
                    posted.tag?.startsWith("activity:") == true && retained.none { posted.tag?.startsWith("activity:${it.registrationId}:") == true }
                }.forEach { manager(context).cancel(it.tag, it.id) }
                retained.mapNotNull { binding -> savedSession(context, binding)?.let { Capture(binding, it) } }
            }
            if (!BuildConfig.FIREBASE_CONFIGURED) { status(ActivityPushAvailability.Unavailable); return }
            val allowed = permitted(context)
            status(if (allowed) ActivityPushAvailability.Pending else ActivityPushAvailability.PermissionRequired)
            val token = if (allowed) withTimeout(3000) { registrationToken() } else null
            val slots = Semaphore(4)
            coroutineScope {
                captures.forEach { captured -> launch { slots.withPermit {
                    try { withTimeout(5000) {
                        if (!current(context, captured)) return@withTimeout
                        val api = client(context, captured.session)
                        if (api.context() != captured.binding.accountId) {
                            status(ActivityPushAvailability.Failed, captured.binding)
                            return@withTimeout
                        }
                        if (!current(context, captured)) return@withTimeout
                        if (api.sessionMember() != captured.binding.memberId) {
                            status(ActivityPushAvailability.Failed, captured.binding)
                            return@withTimeout
                        }
                        if (!current(context, captured)) return@withTimeout
                        if (token == null || !permitted(context)) {
                            api.deletePush(captured.binding.registrationId)
                            status(ActivityPushAvailability.PermissionRequired, captured.binding)
                            return@withTimeout
                        }
                        api.registerPush(captured.binding.registrationId, token, PushPurpose.activity)
                        if (current(context, captured) && permitted(context)) status(ActivityPushAvailability.Ready, captured.binding)
                        else api.deletePush(captured.binding.registrationId)
                    } } catch (cancelled: CancellationException) {
                        status(ActivityPushAvailability.Failed, captured.binding)
                        if (!currentCoroutineContext().isActive) throw cancelled
                    } catch (_: Exception) { status(ActivityPushAvailability.Failed, captured.binding) }
                } } }
            }
        } catch (cancelled: CancellationException) {
            status(ActivityPushAvailability.Failed)
            if (!currentCoroutineContext().isActive) throw cancelled
        } catch (_: Exception) { status(ActivityPushAvailability.Failed) }
    }

    @Suppress("DEPRECATION")
    internal suspend fun registrationToken(): String = suspendCancellableCoroutine { continuation ->
        FirebaseMessaging.getInstance().token.addOnCompleteListener { task ->
            if (continuation.isActive) {
                if (task.isSuccessful) continuation.resume(task.result)
                else continuation.resumeWithException(task.exception ?: IllegalStateException("FCM registration failed"))
            }
        }
    }

    private suspend fun read(context: Context, reference: ActivityPushReference, captured: Capture): Notification? {
        val api = client(context, captured.session)
        return authorizedActivityPush(reference, captured.binding, { current(context, captured) },
            api::context, api::sessionMember, api::activityNotification)
    }

    suspend fun resolveTap(context: Context, tap: ActivityPushTap): ActivityPushDestination? = withContext(Dispatchers.IO) {
        withTimeout(6000) {
            val captured = capture(context, tap.reference, tap.registrationId) ?: return@withTimeout null
            read(context, tap.reference, captured)?.let { ActivityPushDestination(captured.binding, it) }
        }
    }

    suspend fun receive(context: Context, data: Map<String, String>) = withContext(Dispatchers.IO) {
        withTimeout(6000) {
            if (!BuildConfig.FIREBASE_CONFIGURED || !permitted(context)) return@withTimeout
            val reference = ActivityPushReference.parse(data) ?: return@withTimeout
            val captured = capture(context, reference) ?: return@withTimeout
            val eventKey = pushSessionFingerprint(captured.binding.registrationId, reference.key)
            val seen = pushSeen(preferences(context).getString("seen", "").orEmpty())
            if (eventKey in seen) return@withTimeout
            val notification = read(context, reference, captured) ?: return@withTimeout
            if (notification.read) return@withTimeout
            synchronized(lock) {
                if (!current(context, captured) || !permitted(context)) return@withTimeout
                val latestSeen = pushSeen(preferences(context).getString("seen", "").orEmpty())
                if (eventKey in latestSeen) return@withTimeout
                createChannel(context)
                val intent = Intent(context, MainActivity::class.java).setAction(tapAction)
                    .setData(Uri.Builder().scheme("basstok-activity").authority(captured.binding.registrationId).appendPath(reference.notificationId).build())
                    .putExtra("account_id", reference.accountId).putExtra("member_id", reference.memberId)
                    .putExtra("notification_id", reference.notificationId).putExtra("registration_id", captured.binding.registrationId)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                val pending = PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
                val text = if (notification.kind == "Message") localized("New message") else localized("New reply")
                val posted = NotificationCompat.Builder(context, channelId).setSmallIcon(R.drawable.ic_notification)
                    .setContentTitle("Basstok").setContentText(text).setContentIntent(pending)
                    .setCategory(NotificationCompat.CATEGORY_SOCIAL).setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                    .setAutoCancel(true).setOnlyAlertOnce(true).setTimeoutAfter(24 * 60 * 60 * 1000L).build()
                manager(context).activeNotifications.filter { it.tag?.startsWith("activity:") == true }
                    .sortedBy { it.postTime }.dropLast(31).forEach { manager(context).cancel(it.tag, it.id) }
                if (Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(context,
                        Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return@withTimeout
                manager(context).notify("activity:${captured.binding.registrationId}:$eventKey", 0, posted)
                check(preferences(context).edit().putString("seen", (latestSeen + eventKey).takeLast(64).joinToString("\n")).commit())
            }
        }
    }

    fun takeTap(intent: Intent?): ActivityPushTap? {
        if (intent?.action != tapAction) return null
        return runCatching {
            ActivityPushTap(ActivityPushReference(requireNotNull(intent.getStringExtra("account_id")),
                requireNotNull(intent.getStringExtra("member_id")), requireNotNull(intent.getStringExtra("notification_id"))),
                requireNotNull(intent.getStringExtra("registration_id")))
        }.getOrNull().also { intent.action = null; intent.replaceExtras(null as android.os.Bundle?); intent.data = null }
    }
}

class ActivityMessagingService : FirebaseMessagingService() {
    override fun onMessageReceived(message: RemoteMessage) {
        if (message.notification != null) return
        try { runBlocking {
            when (message.data["type"]) {
                "activity" -> ActivityPushRuntime.receive(applicationContext, message.data)
                "phone_call" -> if (message.priority == RemoteMessage.PRIORITY_HIGH && message.ttl == 0)
                    PhoneRuntime.get(applicationContext).receive(message.data)
            }
        } }
        catch (_: Exception) { }
    }

    @Deprecated("Basstok's current server contract uses FCM registration tokens")
    override fun onNewToken(token: String) {
        try { runBlocking {
            supervisorScope {
                launch { runCatching { ActivityPushRuntime.reconcile(applicationContext) } }
                launch { runCatching { PhoneRuntime.get(applicationContext).reconcileRegistration(token) } }
            }
        } }
        catch (_: Exception) { }
    }
}
