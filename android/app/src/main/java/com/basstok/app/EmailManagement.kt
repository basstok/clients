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
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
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

// Connection credentials live only in the current foreground form. They never
// enter saved instance state, community snapshots, retry outboxes or logs.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun EmailManagementScreen(model: BasstokViewModel, close: () -> Unit) {
    val epoch by model.sessionEpoch.collectAsState()
    var showDns by remember(epoch) { mutableStateOf(false) }
    var showDnsCheck by remember(epoch) { mutableStateOf(false) }
    var settings by remember { mutableStateOf<CommunityEmail?>(null) }
    var sender by remember { mutableStateOf("") }
    var host by remember { mutableStateOf("") }
    var port by remember { mutableStateOf("465") }
    var security by remember { mutableStateOf(SmtpSecurity.Tls) }
    var username by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }
    var operation by remember { mutableStateOf<Job?>(null) }
    var generation by remember { mutableLongStateOf(0) }
    var reload by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    fun clear() {
        generation++; operation?.cancel(); operation = null
        username = ""; password = ""; notice = null
        keyboard?.hide()
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) clear() }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); clear() }
    }
    LaunchedEffect(reload) {
        settings = null; error = null
        try {
            val value = model.communityEmail()
            settings = value
            sender = value.smtp?.sender.orEmpty(); host = value.smtp?.host.orEmpty()
            port = (value.smtp?.port ?: 465).toString(); security = value.smtp?.security ?: SmtpSecurity.Tls
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { error = localized("Email settings are unavailable. Check your access and try again.") }
    }
    val ready = settings != null && sender.contains('@') && sender.length <= 254 &&
        host.isNotEmpty() && host.length <= 253 && (port.toIntOrNull() ?: 0) in 1..65535 &&
        username.isNotEmpty() && username.length <= 512 && password.isNotEmpty() && password.length <= 1024
    fun run(save: Boolean) {
        if (!ready || operation != null) return
        keyboard?.hide(); error = null; notice = null
        val input = CommunityEmailInput(SmtpEndpoint(sender, host, port.toInt(), security), username, password)
        val current = ++generation
        operation = scope.launch {
            try {
                val value = if (save) model.saveCommunityEmail(input) else { model.checkCommunityEmail(input); null }
                if (generation != current) return@launch
                if (value != null) { settings = value; username = ""; password = "" }
                notice = if (save) localized("Your mail server is connected.") else localized("The check passed. Delivery is unchanged.")
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (generation != current) return@launch
                if (failure is ApiFailure && (failure.status == 401 || failure.status == 403)) {
                    settings = null; username = ""; password = ""
                }
                error = localized("Couldn’t verify or save these settings. Check your mail server and try again.")
            } finally { if (generation == current) operation = null }
        }
    }
    if (showDns) key(epoch) { DnsManagementScreen(model, close = { showDns = false }) }
    if (showDnsCheck) key(epoch) { EmailDnsCheckScreen(model, close = { showDnsCheck = false }) }
    if (!showDns && !showDnsCheck) Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize()) {
            Scaffold(topBar = { TopAppBar(title = { Text(localized("Community email")) }, navigationIcon = {
                IconButton(onClick = close, modifier = Modifier.testTag("close-email")) {
                    Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                }
            }) }) { padding ->
                Column(Modifier.fillMaxSize().padding(padding).imePadding().verticalScroll(rememberScrollState()),
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Column(Modifier.widthIn(max = 640.dp).fillMaxWidth().padding(20.dp).testTag("email-form"),
                        verticalArrangement = Arrangement.spacedBy(16.dp)) {
                        if (settings != null) {
                            TextButton(onClick = { clear(); showDnsCheck = true }, modifier = Modifier.testTag("email-dns-check")) { Text(localized("Check email DNS")) }
                            TextButton(onClick = { clear(); showDns = true }, modifier = Modifier.testTag("email-dns")) { Text(localized("DNS records")) }
                            Text(localized("Enter only DNS records supplied by your mail provider. SMTP authentication does not verify DNS or change incoming mail."))
                            Text(if (settings?.smtp == null) localized("Using the default mail service") else localized("Using your mail server"), style = MaterialTheme.typography.titleMedium)
                            Text(localized("Use your mail server for community email. Sign-in and recovery use Basstok’s mail service. Member email preferences and unsubscribe links still apply."))
                            OutlinedTextField(sender, { sender = it; notice = null }, label = { Text(localized("Sender address")) }, singleLine = true,
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email), enabled = operation == null, modifier = Modifier.fillMaxWidth())
                            OutlinedTextField(host, { host = it; notice = null }, label = { Text(localized("SMTP server")) }, singleLine = true,
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri), enabled = operation == null, modifier = Modifier.fillMaxWidth())
                            OutlinedTextField(port, { port = it; notice = null }, label = { Text(localized("Port")) }, singleLine = true,
                                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), enabled = operation == null, modifier = Modifier.fillMaxWidth())
                            Text(localized("Connection security"), style = MaterialTheme.typography.titleSmall)
                            SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                                SmtpSecurity.entries.forEachIndexed { index, option -> SegmentedButton(selected = security == option,
                                    shape = SegmentedButtonDefaults.itemShape(index, SmtpSecurity.entries.size),
                                    onClick = { security = option; notice = null }, enabled = operation == null,
                                    label = { Text(if (option == SmtpSecurity.Tls) "TLS" else "STARTTLS") }) }
                            }
                            OutlinedTextField(username, { username = it; notice = null }, label = { Text(localized("Username")) }, singleLine = true,
                                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false), enabled = operation == null, modifier = Modifier.fillMaxWidth())
                            OutlinedTextField(password, { password = it; notice = null }, label = { Text(localized("Password")) }, singleLine = true,
                                visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                                enabled = operation == null, modifier = Modifier.fillMaxWidth())
                            Text(localized("Credentials aren’t saved on this device or returned after you connect."), style = MaterialTheme.typography.bodySmall)
                            OutlinedButton(onClick = { run(false) }, enabled = ready && operation == null,
                                modifier = Modifier.fillMaxWidth().testTag("check-email")) { Text(localized("Check settings")) }
                            Button(onClick = { run(true) }, enabled = ready && operation == null,
                                modifier = Modifier.fillMaxWidth().testTag("save-email")) { Text(localized("Check and use")) }
                            Text(localized("Checking signs in securely without sending a message or changing delivery."), style = MaterialTheme.typography.bodySmall)
                        }
                        if (operation != null || (settings == null && error == null)) CircularProgressIndicator()
                        notice?.let { Text(it) }
                        error?.let { Text(it, modifier = Modifier.testTag("email-error")) }
                        if (settings == null && error != null) TextButton(onClick = { reload++ }) { Text(localized("Try again")) }
                    }
                }
            }
        }
    }
}
