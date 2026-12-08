package com.basstok.app

import android.Manifest
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect

@Composable
internal fun PhoneReadiness(runtime: PhoneRuntime, denied: () -> Unit): Boolean {
    val state by runtime.availability.collectAsStateWithLifecycle()
    val context = LocalContext.current
    var permitted by remember { mutableStateOf(runtime.permitted()) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        permitted = runtime.permitted()
        if (!permitted) denied()
        runtime.retryRegistration()
    }
    val permissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        if (result.values.any { !it }) denied()
        permitted = runtime.permitted()
        runtime.retryRegistration()
    }
    val microphone = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
    val notifications = context.getSystemService(NotificationManager::class.java)
    val status = localized(when (state) {
        PhoneAvailability.Unavailable -> if (BuildConfig.FIREBASE_CONFIGURED) "Call notifications are unavailable for this account."
            else "Device notifications are unavailable in this build."
        PhoneAvailability.PermissionRequired -> if (!microphone) "Allow microphone access to receive calls."
            else if (!notifications.areNotificationsEnabled() || notifications.getNotificationChannel(PhoneTelecom.CHANNEL)?.importance == NotificationManager.IMPORTANCE_NONE)
                "Notifications are off. You can change this in Settings." else "Action unavailable"
        PhoneAvailability.Ready -> "Call notifications are registered on this device."
        PhoneAvailability.Pending -> "Connecting device notifications…"
        PhoneAvailability.Failed -> "Device notifications could not connect. Try again."
    })
    Text(status, style = MaterialTheme.typography.bodySmall)
    if (!permitted) {
        TextButton(onClick = {
            permissions.launch(if (Build.VERSION.SDK_INT >= 33) arrayOf(Manifest.permission.RECORD_AUDIO, Manifest.permission.POST_NOTIFICATIONS)
                else arrayOf(Manifest.permission.RECORD_AUDIO))
        }) { Text(localized("Enable call notifications")) }
        TextButton(onClick = {
            context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")))
        }) { Text(localized("Settings")) }
    }
    if (state == PhoneAvailability.Failed) TextButton(onClick = runtime::retryRegistration) { Text(localized("Retry")) }
    return permitted
}
