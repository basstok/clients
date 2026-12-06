package com.basstok.app

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.net.Uri
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.IBinder
import android.telecom.DisconnectCause
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.content.ContextCompat
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlResult
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal class PhoneTelecom(private val context: Context, private val scope: CoroutineScope) {
    companion object { const val CHANNEL = "phone-calls"; const val ACTION = "com.basstok.app.PHONE_CALL" }
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val callsManager by lazy { CallsManager(context) }
    private var registered = false
    private var current: Entry? = null

    fun available(): Boolean = runCatching {
        check(context.packageManager.hasSystemFeature(PackageManager.FEATURE_TELECOM))
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.MANAGE_OWN_CALLS) != PackageManager.PERMISSION_GRANTED)
            throw SecurityException("System calling permission unavailable")
        manager.createNotificationChannel(NotificationChannel(CHANNEL, localized("Phone calls"), NotificationManager.IMPORTANCE_HIGH).apply {
            setSound(RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE), AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE).build())
            enableVibration(true)
        })
        check(manager.getNotificationChannel(CHANNEL).importance != NotificationManager.IMPORTANCE_NONE)
        if (!registered) { callsManager.registerAppWithTelecom(CallsManager.CAPABILITY_BASELINE); registered = true }
        true
    }.getOrDefault(false)

    fun open(descriptor: PhoneSystemDescriptor, fingerprint: String, callbacks: PhoneSystemCallbacks,
        authorized: () -> Boolean, callsCleanup: () -> Unit): PhoneSystemCall {
        check(current == null && available())
        return Entry(descriptor, fingerprint, callbacks, authorized, callsCleanup).also { current = it }
    }

    fun action(key: String, id: String, fingerprint: String, action: String) {
        val entry = current ?: return
        if (entry.descriptor.key != key || entry.callId() != id || entry.fingerprint != fingerprint) return
        if (action == "retry" && entry.failed) { entry.retry(); return }
        if (entry.closing || !entry.authorized()) { scope.launch { runCatching { entry.callbacks.end() } }; return }
        when (action) {
            "answer" -> if (entry.descriptor.incoming) entry.callbacks.answer()
            "end" -> scope.launch { runCatching { entry.callbacks.end() } }
            "mute" -> if (entry.state.live) entry.callbacks.mute(!entry.state.muted)
        }
    }

    private inner class Entry(val descriptor: PhoneSystemDescriptor, val fingerprint: String,
        val callbacks: PhoneSystemCallbacks, val authorized: () -> Boolean, val retry: () -> Unit) : PhoneSystemCall {
        var state = ForegroundPhoneState()
        var closing = false
        var failed = false
        private var disconnected = false
        private var active = false
        private var added = false
        private val control = CompletableDeferred<CallControlScope>()
        private val notificationReady = CompletableDeferred<Unit>()
        private val activation = Mutex()
        private val teardown = Mutex()
        private var job: Job? = null
        private var muteObserver: Job? = null
        private var bound = false
        private var notificationService: PhoneCallNotificationService.LocalBinder? = null
        private val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName, binder: IBinder) {
                if (!bound || closing || current !== this@Entry) return
                try {
                    check(authorized())
                    notificationService = binder as PhoneCallNotificationService.LocalBinder
                    post()
                    notificationReady.complete(Unit)
                } catch (failure: Exception) {
                    notificationFailed(failure)
                }
            }

            override fun onServiceDisconnected(name: ComponentName) {
                notificationService = null
                notificationFailed(IllegalStateException("Call notification service disconnected"))
            }

            override fun onNullBinding(name: ComponentName) {
                notificationFailed(IllegalStateException("Call notification service unavailable"))
            }

            override fun onBindingDied(name: ComponentName) { onServiceDisconnected(name) }
        }

        private fun notificationFailed(failure: Exception) {
            notificationReady.completeExceptionally(failure)
            if (!closing) scope.launch { runCatching { callbacks.end() } }
        }

        fun callId() = state.call?.id ?: descriptor.key

        fun start() {
            job = scope.launch(start = CoroutineStart.LAZY) {
                try {
                    if (ContextCompat.checkSelfPermission(context, Manifest.permission.MANAGE_OWN_CALLS) != PackageManager.PERMISSION_GRANTED)
                        throw SecurityException("System calling permission unavailable")
                    callsManager.addCall(
                        CallAttributesCompat(localized(if (descriptor.incoming) "External caller" else "Phone calls"),
                            if (descriptor.incoming) Uri.parse(descriptor.address) else Uri.fromParts("tel", descriptor.address, null),
                            if (descriptor.incoming) CallAttributesCompat.DIRECTION_INCOMING else CallAttributesCompat.DIRECTION_OUTGOING,
                            callCapabilities = 0),
                        onAnswer = {
                            check(!closing && authorized())
                            active = true
                            callbacks.answer()
                        },
                        onDisconnect = {
                            disconnected = true
                            muteObserver?.cancel()
                            callbacks.end()
                        },
                        onSetActive = { check(!closing && authorized() && state.live); active = true },
                        onSetInactive = { callbacks.end() },
                    ) {
                        added = true
                        control.complete(this)
                        if (!closing && authorized()) {
                            try {
                                bound = context.bindService(Intent(context, PhoneCallNotificationService::class.java),
                                    connection, Context.BIND_AUTO_CREATE)
                                check(bound) { "Call notification service unavailable" }
                            } catch (failure: Exception) { notificationFailed(failure) }
                        } else notificationReady.cancel()
                        if (!closing) muteObserver = launch { isMuted.collect { muted -> if (!closing && authorized()) callbacks.mute(muted) } }
                    }
                } catch (failure: Exception) {
                    control.completeExceptionally(failure)
                    notificationReady.completeExceptionally(failure)
                } finally {
                    disconnected = true
                    if (!closing) runCatching { callbacks.end() }
                }
            }
            requireNotNull(job).start()
        }

        override suspend fun ready() {
            check(!closing && authorized())
            if (job == null) start()
            withTimeout(5000) { control.await(); notificationReady.await() }
            check(!closing && authorized())
        }

        override suspend fun answer() = activation.withLock {
            ready()
            if (!active) {
                check(control.await().answer(CallAttributesCompat.CALL_TYPE_AUDIO_CALL) is CallControlResult.Success)
                active = true
            }
        }

        override suspend fun live() = activation.withLock {
            ready()
            if (!active) {
                check(control.await().setActive() is CallControlResult.Success)
                active = true
            }
        }

        override fun update(state: ForegroundPhoneState) {
            this.state = state
            if (added && !closing) post()
        }

        override suspend fun close() = teardown.withLock {
            closing = true
            muteObserver?.cancel()
            if (job == null) disconnected = true
            withTimeout(5000) {
                if (!disconnected) {
                    val platform = try { control.await() }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { null }
                    if (platform != null) {
                        check(platform.disconnect(DisconnectCause(DisconnectCause.LOCAL)) is CallControlResult.Success)
                        disconnected = true
                    } else {
                        job?.cancel()
                        disconnected = true
                    }
                }
                job?.join()
                notificationService?.remove()
                if (bound) { context.unbindService(connection); bound = false }
                notificationService?.destroyed?.await()
            }
            notificationService = null
            notificationReady.cancel()
            failed = false
            if (current === this) current = null
        }

        override fun cleanupFailed() { failed = true; runCatching { post() } }

        private fun pending(action: String): PendingIntent {
            val intent = Intent(context, PhoneCallActionReceiver::class.java).setAction(ACTION).setData(
                Uri.Builder().scheme("basstok-phone").authority(descriptor.key).appendPath(callId())
                    .appendPath(fingerprint).appendPath(action).build())
            return PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        }

        private fun post() {
            if (android.os.Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(context,
                    Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
                throw SecurityException("Call notification permission unavailable")
            val person = Person.Builder().setName(localized(if (descriptor.incoming) "External caller" else "Phone calls")).setImportant(true).build()
            val incoming = descriptor.incoming && !state.answering && !state.live && !failed
            val notification = NotificationCompat.Builder(context, CHANNEL).setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(localized("Phone calls"))
                .setSubText(descriptor.account)
                .setContentText(if (failed) localized("Couldn’t finish closing the call. Retry to restore call audio.")
                    else if (!state.live && !incoming) localized("Connecting call…") else descriptor.address)
                .setCategory(NotificationCompat.CATEGORY_CALL).setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setOngoing(true).setOnlyAlertOnce(true).setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
                .setStyle(if (incoming) NotificationCompat.CallStyle.forIncomingCall(person, pending("end"), pending("answer"))
                    else NotificationCompat.CallStyle.forOngoingCall(person, pending("end")))
            if (failed) notification.addAction(0, localized("Retry"), pending("retry"))
            else if (state.live) notification.addAction(0, localized(if (state.muted) "Unmute" else "Mute"), pending("mute"))
            notificationService?.post(notification.build())
        }
    }
}

class PhoneCallActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != PhoneTelecom.ACTION) return
        if (intent.component != android.content.ComponentName(context, PhoneCallActionReceiver::class.java)) return
        val uri = intent.data ?: return
        if (uri.scheme != "basstok-phone" || uri.pathSegments.size != 3 || uri.query != null || uri.fragment != null) return
        val key = uri.host ?: return
        val parts = uri.pathSegments
        PhoneRuntime.get(context).notificationAction(key, parts[0], parts[1], parts[2])
    }
}
