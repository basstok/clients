package com.basstok.app

import android.Manifest
import android.content.Intent
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun NotificationPreferencesFields(load: suspend () -> Boolean, save: suspend (Boolean) -> Boolean) {
    var enabled by remember { mutableStateOf<Boolean?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    suspend fun read() {
        busy = true; error = null; enabled = null
        try { enabled = load() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { error = localized("Notification preferences are unavailable. Try again.") }
        finally { busy = false }
    }
    LaunchedEffect(Unit) { read() }
    Text(localized("Notification emails"), style = MaterialTheme.typography.titleMedium)
    Text(localized("Required sign-in, security and account emails are always separate."))
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(localized("Optional notification emails"), Modifier.weight(1f))
        Switch(checked = enabled == true, enabled = enabled != null && !busy, onCheckedChange = { requested ->
            busy = true; error = null
            scope.launch {
                try { enabled = save(requested) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) {
                    enabled = null
                    error = localized("The preference change is not confirmed. Read the current preference before trying again.")
                } finally { busy = false }
            }
        }, modifier = Modifier.testTag("notification-email-toggle").semantics { contentDescription = localized("Optional notification emails") })
    }
    if (busy) CircularProgressIndicator(Modifier.size(24.dp))
    error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.testTag("notification-preferences-error")) }
    TextButton(onClick = { scope.launch { read() } }, enabled = !busy,
        modifier = Modifier.testTag("notification-preferences-reload")) { Text(localized("Read current preference")) }
}

@Composable
internal fun ActivityPushPermissionFields() {
    val context = LocalContext.current
    val availability by ActivityPushRuntime.availability.collectAsState()
    var permitted by remember { mutableStateOf(ActivityPushRuntime.permitted(context)) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        permitted = ActivityPushRuntime.permitted(context)
        ActivityPushRuntime.retry(context.applicationContext)
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                permitted = ActivityPushRuntime.permitted(context)
                ActivityPushRuntime.retry(context.applicationContext)
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    Text(localized("Activity notifications"), style = MaterialTheme.typography.titleMedium)
    if (!BuildConfig.FIREBASE_CONFIGURED) Text(localized("Device notifications are unavailable in this build."))
    else {
        Text(localized(when {
            !permitted -> "Device notifications are off."
            availability == ActivityPushAvailability.Ready -> "Device notifications are enabled."
            availability == ActivityPushAvailability.Failed -> "Device notifications could not connect. Try again."
            else -> "Connecting device notifications…"
        }))
        if (!permitted && Build.VERSION.SDK_INT >= 33) TextButton(onClick = {
            ActivityPushRuntime.createChannel(context)
            permission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }) { Text(localized("Enable device notifications")) }
        TextButton(onClick = {
            context.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))
        }) { Text(localized("Notification settings")) }
        if (permitted && availability != ActivityPushAvailability.Ready) TextButton(onClick = {
            ActivityPushRuntime.retry(context.applicationContext)
        }) { Text(localized("Retry")) }
    }
}
