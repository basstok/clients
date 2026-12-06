package com.basstok.app

import android.app.Notification
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Binder
import android.os.Build
import android.os.IBinder
import androidx.core.app.ServiceCompat
import kotlinx.coroutines.CompletableDeferred

class PhoneCallNotificationService : Service() {
    internal companion object { const val NOTIFICATION_ID = 2001 }

    internal inner class LocalBinder : Binder() {
        val destroyed = CompletableDeferred<Unit>()
        private var promoted = false

        fun post(notification: Notification) {
            ServiceCompat.startForeground(this@PhoneCallNotificationService, NOTIFICATION_ID, notification,
                if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL else 0)
            promoted = true
        }

        fun remove() {
            if (promoted) { stopForeground(STOP_FOREGROUND_REMOVE); promoted = false }
        }
    }

    private val binder = LocalBinder()

    override fun onBind(intent: Intent): IBinder = binder

    override fun onDestroy() {
        binder.remove()
        binder.destroyed.complete(Unit)
        super.onDestroy()
    }
}
