package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.basstok.app.api.ApiFailure
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

// Foreground-only inputs: no saved
// instance state, outbox or credential persistence. A check is not enrollment.
private enum class StorageAction { Check, Move, Resume }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun StorageManagementScreen(model: BasstokViewModel, close: () -> Unit) {
    var storage by remember { mutableStateOf<AccountStorage?>(null) }
    var endpoint by remember { mutableStateOf("") }
    var region by remember { mutableStateOf("") }
    var bucket by remember { mutableStateOf("") }
    var accessKey by remember { mutableStateOf("") }
    var secretKey by remember { mutableStateOf("") }
    var token by remember { mutableStateOf("") }
    var temporary by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var verified by remember { mutableStateOf(false) }
    var confirmMove by remember { mutableStateOf(false) }
    var checking by remember { mutableStateOf<Job?>(null) }
    var checkGeneration by remember { mutableLongStateOf(0) }
    var loadRevision by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current
    val uri = LocalUriHandler.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle

    fun clear() {
        checkGeneration++
        checking?.cancel(); checking = null
        accessKey = ""; secretKey = ""; token = ""; verified = false; confirmMove = false
        keyboard?.hide()
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) clear() }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); clear() }
    }
    LaunchedEffect(loadRevision) {
        storage = null; error = null
        try {
            val value = model.accountStorage()
            storage = value
            endpoint = value.target?.endpoint.orEmpty()
            region = value.target?.region.orEmpty()
            bucket = value.target?.bucket.orEmpty()
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { error = localized("Storage is unavailable. Check your access and try again.") }
    }
    val ready = endpoint.startsWith("https://") && region.isNotEmpty() && bucket.length >= 3 &&
        accessKey.isNotEmpty() && secretKey.isNotEmpty()
    fun run(action: StorageAction) {
        if (checking != null || (action != StorageAction.Resume && !ready)) return
        keyboard?.hide(); error = null; verified = false
        val input = CustomerStorageInput(CustomerStorageTarget(endpoint, region, bucket), accessKey, secretKey, token.ifEmpty { null })
        val generation = ++checkGeneration
        checking = scope.launch {
            try {
                val result = when (action) {
                    StorageAction.Check -> { model.checkAccountStorage(input); null }
                    StorageAction.Move -> model.activateAccountStorage(input)
                    StorageAction.Resume -> model.resumeAccountStorage()
                }
                if (generation != checkGeneration) return@launch
                verified = action == StorageAction.Check
                if (result != null) {
                    storage = result; accessKey = ""; secretKey = ""; token = ""
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (generation != checkGeneration) return@launch
                if (failure is ApiFailure && (failure.status == 401 || failure.status == 403)) {
                    storage = null; accessKey = ""; secretKey = ""; token = ""
                    error = localized("Storage is unavailable. Check your access and try again.")
                } else {
                    error = if (action == StorageAction.Check)
                        localized("Couldn’t verify this bucket. Check its address, credentials and access, then try again.")
                    else localized("Check storage status before trying again. A move already started continues without this screen.")
                    if (action != StorageAction.Check) {
                        try {
                            val result = model.accountStorage()
                            if (generation == checkGeneration) storage = result
                        } catch (cancelled: CancellationException) { throw cancelled }
                        catch (_: Exception) { /* Keep the exact retry and the current notice. */ }
                    }
                }
            } finally { if (generation == checkGeneration) checking = null }
        }
    }
    Dialog(onDismissRequest = close, properties = DialogProperties(
        usePlatformDefaultWidth = false,
    )) {
        Scaffold(topBar = {
            TopAppBar(title = { Text(localized("Data and storage")) }, navigationIcon = {
                IconButton(onClick = close, modifier = Modifier.testTag("close-storage")) {
                    Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                }
            })
        }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
                Column(Modifier.widthIn(max = 720.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                    .imePadding().padding(20.dp).testTag("storage-form"), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                    val current = storage
                    if (current == null && error == null) CircularProgressIndicator()
                    if (current != null) {
                        Text(localized("Current storage"), style = MaterialTheme.typography.titleMedium)
                        Text(when (current.custody) {
                            StorageCustody.Managed -> localized("Managed by Basstok")
                            StorageCustody.Transferring -> localized("Moving to your bucket")
                            StorageCustody.CustomerOwned -> localized("Your bucket")
                        })
                        current.target?.let {
                            Text(it.bucket)
                            Text(it.region + "\n" + it.endpoint, style = MaterialTheme.typography.bodySmall)
                        }
                        HorizontalDivider()
                        if (current.transfer != null) {
                            Text(localized("Community activity is paused while your data moves. You can leave this screen."))
                            Text(localized("{0} copied", android.text.format.Formatter.formatShortFileSize(androidx.compose.ui.platform.LocalContext.current, current.transfer.bytesCopied)),
                                modifier = Modifier.testTag("storage-progress"), color = MaterialTheme.colorScheme.onSurfaceVariant)
                            TextButton(onClick = { loadRevision++ }, enabled = checking == null,
                                modifier = Modifier.testTag("refresh-storage")) { Text(localized("Refresh status")) }
                            Button(onClick = { run(StorageAction.Resume) }, enabled = checking == null,
                                modifier = Modifier.testTag("resume-storage")) { Text(localized("Resume transfer")) }
                            Text(localized("If the move was interrupted, check your bucket’s access and resume. Already copied data is kept."),
                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        } else {
                            Text(localized("S3-compatible bucket"), style = MaterialTheme.typography.titleMedium)
                            Text((if (current.custody == StorageCustody.Managed)
                                localized("Check an empty bucket without moving your community’s data. ")
                            else localized("Check access to your connected bucket without changing your community’s data. ")) +
                                localized("Basstok creates and removes temporary test data during the check."),
                                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            StorageField(localized("Endpoint URL"), "storage-endpoint", endpoint, 2048, checking == null && current.custody == StorageCustody.Managed, keyboardType = KeyboardType.Uri) {
                                endpoint = it; verified = false; error = null
                            }
                            StorageField(localized("Region"), "storage-region", region, 64, checking == null && current.custody == StorageCustody.Managed) { region = it; verified = false; error = null }
                            StorageField(localized("Bucket name"), "storage-bucket", bucket, 63, checking == null && current.custody == StorageCustody.Managed) { bucket = it; verified = false; error = null }
                            Text(localized("Access"), style = MaterialTheme.typography.titleMedium)
                            StorageField(localized("Access key ID"), "storage-access-key", accessKey, 256, checking == null, secret = true) { accessKey = it; verified = false; error = null }
                            StorageField(localized("Secret access key"), "storage-secret-key", secretKey, 1024, checking == null, secret = true) { secretKey = it; verified = false; error = null }
                            TextButton(onClick = { temporary = !temporary }) { Text(localized("Temporary credentials")) }
                            if (temporary) StorageField(localized("Session token"), "storage-session-token", token, 4096, checking == null, secret = true) { token = it; verified = false; error = null }
                            Text(localized("Use credentials dedicated to this bucket. They aren’t saved on your device. Basstok retains them privately only when you move your community."),
                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            Button(onClick = { run(StorageAction.Check) }, enabled = ready && checking == null, modifier = Modifier.testTag("check-storage")) {
                                Text(if (checking == null) localized("Check bucket") else localized("Checking bucket…"))
                            }
                            if (checking != null) LinearProgressIndicator(Modifier.fillMaxWidth())
                            if (verified) {
                                Text(localized("Bucket check passed"), modifier = Modifier.testTag("storage-verified"), style = MaterialTheme.typography.titleMedium)
                                Text(localized("Your current storage is unchanged."))
                                if (current.custody == StorageCustody.Managed)
                                    Button(onClick = { confirmMove = true }, enabled = checking == null,
                                        modifier = Modifier.testTag("activate-storage")) { Text(localized("Move community…")) }
                            }
                            Text(localized("Your provider manages cleanup of unfinished uploads. Keep completed community data; don’t apply expiry rules to it."),
                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                    error?.let {
                        Text(it, modifier = Modifier.testTag("storage-error"), color = MaterialTheme.colorScheme.error)
                        if (storage == null) TextButton(onClick = { loadRevision++ }) { Text(localized("Try again")) }
                    }
                    TextButton(onClick = { uri.openUri("https://github.com/basstok/storage") }) { Text(localized("Bucket requirements")) }
                }
            }
        }
    }
    if (confirmMove) AlertDialog(onDismissRequest = { confirmMove = false },
        title = { Text(localized("Move your community?")) },
        text = { Text(localized("Your community will pause while its data moves to {0}. Unfinished uploads may need to be started again. The move continues if you close Basstok.", bucket)) },
        confirmButton = { TextButton(onClick = { confirmMove = false; run(StorageAction.Move) }) { Text(localized("Move community")) } },
        dismissButton = { TextButton(onClick = { confirmMove = false }) { Text(localized("Not now")) } })
}

@Composable
private fun StorageField(label: String, tag: String, value: String, limit: Int, enabled: Boolean,
                         secret: Boolean = false, keyboardType: KeyboardType = KeyboardType.Ascii, change: (String) -> Unit) {
    OutlinedTextField(value, { if (it.toByteArray(Charsets.UTF_8).size <= limit) change(it) },
        label = { Text(label) }, singleLine = true, enabled = enabled,
        visualTransformation = if (secret) PasswordVisualTransformation() else VisualTransformation.None,
        keyboardOptions = KeyboardOptions(keyboardType = if (secret) KeyboardType.Password else keyboardType, autoCorrectEnabled = false),
        modifier = Modifier.fillMaxWidth().testTag(tag))
}
