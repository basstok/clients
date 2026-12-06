package com.basstok.app



import android.graphics.Bitmap
import android.graphics.Color
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import java.util.UUID

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChatFaxSend(chatId: String, model: BasstokViewModel, initialRecipient: String = "",
    requiresCustomerLine: Boolean = false, dismiss: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val current by model.state.collectAsStateWithLifecycle()
    val epoch by model.sessionEpoch.collectAsStateWithLifecycle()
    val admitted = remember { epoch }
    var calling by remember { mutableStateOf<ChatCalling?>(null) }
    var customerLineSelected by remember {
        mutableStateOf(requiresCustomerLine || current.selectedChat?.takeIf { it.id == chatId }?.callingAddress != null)
    }
    var recipient by remember { mutableStateOf(initialRecipient) }
    var pages by remember { mutableStateOf<List<FaxPageInput>>(emptyList()) }
    var pageIndex by remember { mutableIntStateOf(0) }
    var preparing by remember { mutableStateOf(false) }
    var sending by remember { mutableStateOf(false) }
    var attempted by remember { mutableStateOf(false) }
    var status by remember { mutableStateOf<String?>(null) }
    var active by remember { mutableStateOf(true) }
    var needsConnection by remember { mutableStateOf(false) }
    var showsConnection by remember { mutableStateOf(false) }
    var checkingConnection by remember { mutableStateOf(false) }
    fun close() { active = false; pages = emptyList(); recipient = ""; dismiss() }
    fun authorized() = active && model.sessionEpoch.value == admitted && model.state.value.signedIn &&
        model.state.value.selectedChat?.id == chatId
    suspend fun refreshConnection() {
        if (!authorized() || attempted || checkingConnection) return
        checkingConnection = true
        try {
            val value = model.chatCalling(chatId, ChatCallingAction.Load)
            currentCoroutineContext().ensureActive()
            if (authorized()) {
                calling = value
                if (value.connection != null) customerLineSelected = true
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            if (authorized()) {
                calling = null
                if (needsConnection) status = "Couldn’t update phone status. Refresh status before making changes."
            }
        } finally { checkingConnection = false }
    }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null && !preparing && !attempted && authorized()) {
            preparing = true; status = null; pages = emptyList(); pageIndex = 0
            scope.launch {
                try {
                    val value = FaxDocument.prepare(context, uri)
                    ensureActive()
                    if (authorized()) pages = value
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) {
                    if (authorized()) status = "This PDF could not be prepared. Use an unlocked PDF of up to 20 pages and 20 MB with ordinary page sizes."
                } finally { preparing = false }
            }
        }
    }
    LaunchedEffect(Unit) { refreshConnection() }
    LaunchedEffect(epoch, current.selectedChat?.id, current.signedIn) { if (!authorized()) close() }
    DisposableEffect(Unit) { onDispose { active = false } }
    Dialog(onDismissRequest = ::close, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        val view = LocalView.current
        val window = (view.parent as? DialogWindowProvider)?.window
        val lightBackground = MaterialTheme.colorScheme.surface.luminance() > 0.5f
        SideEffect {
            window?.let {
                WindowCompat.getInsetsController(it, view).apply {
                    isAppearanceLightStatusBars = lightBackground
                    isAppearanceLightNavigationBars = lightBackground
                }
            }
        }
        Surface(Modifier.fillMaxSize().testTag("fax-form")) {
            Column(Modifier.safeDrawingPadding().fillMaxSize()) {
                TopAppBar(title = { Text(localized("Send fax")) }, navigationIcon = {
                    TextButton(onClick = ::close, modifier = Modifier.testTag("fax-close")) { Text(localized("Done")) }
                })
                Column(Modifier.weight(1f).widthIn(max = 640.dp).fillMaxWidth().align(Alignment.CenterHorizontally)
                    .verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                    Text(calling?.connection?.address ?: localized(if (customerLineSelected) "Calling account unavailable" else "Account fax"),
                        style = MaterialTheme.typography.bodySmall)
                    OutlinedTextField(recipient, { recipient = it.take(512) }, label = {
                        Text(localized(if (customerLineSelected) "Recipient phone number or address" else "Recipient phone number"))
                    },
                        singleLine = true, enabled = !attempted && !preparing, modifier = Modifier.fillMaxWidth().testTag("fax-recipient"),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii, imeAction = ImeAction.Done, autoCorrectEnabled = false))
                    OutlinedButton(onClick = { picker.launch(arrayOf("application/pdf")) }, enabled = !attempted && !preparing,
                        modifier = Modifier.testTag("fax-choose")) {
                        Text(localized(if (pages.isEmpty()) "Choose PDF" else "Replace PDF"))
                    }
                    Text(localized("Up to 20 pages and 20 MB. Review the black-and-white pages before sending."), style = MaterialTheme.typography.bodySmall)
                    if (preparing) { LinearProgressIndicator(Modifier.fillMaxWidth()); Text(localized("Preparing document…")) }
                    pages.getOrNull(pageIndex)?.let { page ->
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            TextButton(onClick = { pageIndex-- }, enabled = pageIndex > 0) { Text(localized("Previous")) }
                            Text(localized("Page {0} of {1}", pageIndex + 1, pages.size), modifier = Modifier.weight(1f))
                            TextButton(onClick = { pageIndex++ }, enabled = pageIndex + 1 < pages.size) { Text(localized("Next")) }
                        }
                        val bitmap = remember(page) {
                            val height = maxOf(1, page.height / 4)
                            val pixels = IntArray(432 * height) { index ->
                                if (page.black((index % 432) * 4, (index / 432) * 4)) Color.BLACK else Color.WHITE
                            }
                            Bitmap.createBitmap(pixels, 432, height, Bitmap.Config.ARGB_8888).asImageBitmap()
                        }
                        Image(bitmap, localized("Fax preview"), Modifier.fillMaxWidth().aspectRatio(page.width * 77f / (page.height * 80.4f)),
                            contentScale = ContentScale.FillBounds)
                    }
                    status?.let { Text(localized(it)) }
                    if (sending) { LinearProgressIndicator(Modifier.fillMaxWidth()); Text(localized("Sending fax…")) }
                    if (attempted) Text(localized("Sending may continue after you leave. Check this Chat before sending another fax."))
                    else Button(onClick = {
                        val connection = calling?.connection
                        if (!authorized() || attempted || preparing || checkingConnection) return@Button
                        if (calling?.faxSendingAvailable != true || customerLineSelected && connection == null) {
                            needsConnection = true
                            scope.launch { refreshConnection() }
                            return@Button
                        }
                        val input = FaxSendInput(connection?.connectionId, recipient, pages)
                        val identity = UUID.randomUUID().toString()
                        attempted = true; sending = true; status = null
                        scope.launch {
                            try {
                                val value = model.sendFax(chatId, identity, input)
                                ensureActive()
                                if (authorized()) status = when (value.fax?.status) {
                                    "delivered" -> "Fax delivered."
                                    "failed" -> "Fax failed. Check this Chat for details."
                                    else -> "Fax delivery is unconfirmed. Check with the recipient before sending another fax."
                                }
                            } catch (cancelled: CancellationException) { throw cancelled }
                            catch (_: Exception) {
                                if (authorized()) status = "The result could not be confirmed. Check this Chat before sending another fax."
                            } finally { sending = false }
                        }
                    }, enabled = !preparing && !checkingConnection && pages.isNotEmpty() &&
                        (if (customerLineSelected) validSipRecipient(recipient) else validCallingNumber(recipient)),
                        modifier = Modifier.testTag("fax-send")) {
                        Text(localized("Send fax"))
                    }
                    Text(localized(if (customerLineSelected) "Your provider must support fax calls. Charges may apply."
                        else "Uses this Account’s calling credit. Delivery depends on the destination and available balance."),
                        style = MaterialTheme.typography.bodySmall)
                    if (needsConnection && !attempted) {
                        if (checkingConnection) LinearProgressIndicator(Modifier.fillMaxWidth())
                        if (calling?.faxSendingAvailable == true && (!customerLineSelected || calling?.connection != null)) {
                            Text(localized("Ready to send. Review your document, then choose Send fax."))
                        } else {
                            Text(localized(if (customerLineSelected) "Connect to send" else "Account fax is unavailable"),
                                style = MaterialTheme.typography.titleMedium)
                            Text(localized(if (customerLineSelected) "Your document stays here while you connect a fax-capable calling account."
                                else "Keep your document here and check availability again. Only the Account creator can spend its calling credit."))
                            if (calling?.connection != null)
                                Text(localized("Fax sending is unavailable. Check the calling account and try again."))
                            if (customerLineSelected || calling?.canManage == true || current.accountSafety?.pendingInitialFounder == true)
                                TextButton(onClick = { showsConnection = true }, modifier = Modifier.testTag("fax-connect")) {
                                    Text(localized("Phone settings"))
                                }
                            TextButton(onClick = { scope.launch { refreshConnection() } }, enabled = !checkingConnection,
                                modifier = Modifier.testTag("fax-check-connection")) { Text(localized("Refresh status")) }
                        }
                    }
                }
            }
        }
    }
    if (showsConnection && authorized()) ChatCallingSheet(chatId, model, setupOnly = true) {
        showsConnection = false
        scope.launch { refreshConnection() }
    }
}
