package com.basstok.app

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.CancellationSignal
import android.os.Build
import android.os.Process
import android.provider.ContactsContract
import android.provider.ContactsPickerSessionContract
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal fun pickedPhoneNumber(input: String): String? {
    if (input.toByteArray().size > 64 || input.any { it !in "0123456789+ ()-." }) return null
    return input.filter { it !in " ()-." }.takeIf { value -> value.any { it in '0'..'9' } }
}

internal suspend fun readPickedPhoneNumber(context: Context, uri: Uri): String? = coroutineScope {
    if (uri.scheme != "content" || uri.authority.isNullOrEmpty() || uri.fragment != null ||
        uri.toString().length > 512 || context.checkUriPermission(uri, Process.myPid(), Process.myUid(),
            Intent.FLAG_GRANT_READ_URI_PERMISSION) != PackageManager.PERMISSION_GRANTED) return@coroutineScope null
    val signal = CancellationSignal()
    val deadline = launch { try { delay(5000) } finally { signal.cancel() } }
    try {
        withContext(Dispatchers.IO) {
            val columns = arrayOf(ContactsContract.Data.MIMETYPE, ContactsContract.CommonDataKinds.Phone.NUMBER)
            context.contentResolver.query(uri, columns, null, null, null, signal)?.use { cursor ->
                if (cursor.count != 1 || !cursor.moveToFirst() ||
                    cursor.getString(0) != ContactsContract.CommonDataKinds.Phone.CONTENT_ITEM_TYPE) null
                else cursor.getString(1)?.let(::pickedPhoneNumber)
            }
        }
    } finally { deadline.cancel() }
}

@Composable
internal fun PhoneContactButton(authorization: StateFlow<Long>, enabled: Boolean,
    modifier: Modifier = Modifier.testTag("calls-contacts"), selected: (String) -> Unit) {
    val context = LocalContext.current
    val keyboard = LocalSoftwareKeyboardController.current
    val scope = rememberCoroutineScope()
    val epoch by authorization.collectAsStateWithLifecycle()
    val currentSelected by rememberUpdatedState(selected)
    var request by remember { mutableStateOf<Long?>(null) }
    var operation by remember { mutableStateOf<Job?>(null) }
    var failure by remember { mutableStateOf(false) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val admitted = request
        request = null
        if (admitted != null && admitted == authorization.value && result.resultCode == Activity.RESULT_OK) {
            val uri = result.data?.data
            if (uri == null) failure = true
            else operation = scope.launch {
                try {
                    val value = readPickedPhoneNumber(context, uri)
                    ensureActive()
                    if (admitted == authorization.value) {
                        if (value != null) currentSelected(value) else failure = true
                    }
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { if (admitted == authorization.value) failure = true }
                finally { if (operation == currentCoroutineContext()[Job]) operation = null }
            }
        }
    }
    DisposableEffect(epoch) {
        onDispose { request = null; operation?.cancel(); failure = false }
    }
    TextButton(onClick = {
        keyboard?.hide()
        failure = false
        request = authorization.value
        try {
            val intent = Intent(Intent.ACTION_PICK).setType(ContactsContract.CommonDataKinds.Phone.CONTENT_TYPE)
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, false)
            if (Build.VERSION.SDK_INT >= 37) intent.putExtra(ContactsPickerSessionContract.EXTRA_PICK_CONTACTS_SELECTION_LIMIT, 1)
            picker.launch(intent)
        } catch (_: Exception) { request = null; failure = true }
    }, enabled = enabled && request == null && operation?.isActive != true, modifier = modifier) {
        Text(localized("Choose from contacts"))
    }
    if (failure) Text(localized("Couldn’t use that contact. Enter the phone number instead."), color = MaterialTheme.colorScheme.error)
}
