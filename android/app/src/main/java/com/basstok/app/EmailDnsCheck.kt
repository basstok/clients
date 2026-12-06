package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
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


@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun EmailDnsCheckScreen(model: BasstokViewModel, close: () -> Unit) {
    var claims by remember { mutableStateOf<List<DnsClaim>?>(null) }
    var claimID by remember { mutableStateOf("") }
    var name by remember { mutableStateOf("") }
    var type by remember { mutableStateOf("TXT") }
    var value by remember { mutableStateOf("") }
    var priority by remember { mutableStateOf("") }
    var notice by remember { mutableStateOf<String?>(null) }
    var operation by remember { mutableStateOf<Job?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    var generation by remember { mutableLongStateOf(0) }
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) { generation++; operation?.cancel(); operation = null; notice = null }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); generation++; operation?.cancel() }
    }
    LaunchedEffect(reload) {
        try {
            claims = model.emailDnsClaims().filter { it.state != DnsClaimState.Pending }
            claimID = claims?.firstOrNull()?.id.orEmpty()
            notice = null
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { notice = localized("DNS could not be checked. Try again later.") }
    }
    fun edited() { notice = null }
    fun check() {
        val claim = claims?.firstOrNull { it.id == claimID } ?: return
        val record = EmailDnsRecord(name, type, value, if (type == "MX") priority.toIntOrNull() else null)
        notice = null
        val current = ++generation
        operation = scope.launch {
            try {
                val result = model.checkEmailDns(claim, record)
                if (generation == current) notice = localized(result.message)
            }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (generation != current) return@launch
                if (failure is ApiFailure && failure.status in listOf(401, 403, 404, 409)) claims = null
                notice = localized("Check the record details and your domain access, then try again.")
            } finally { if (generation == current) operation = null }
        }
    }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(topBar = { TopAppBar(title = { Text(localized("Check email DNS")) }, navigationIcon = {
            IconButton(onClick = close) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
        }) }) { padding ->
            Column(Modifier.fillMaxSize().padding(padding).imePadding().verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Text(localized("Compare one exact TXT, CNAME or MX record from your email provider with a current DNS lookup. Enter TXT values without surrounding DNS quotes."))
                Text(localized("DNS may be cached. A match does not confirm provider approval, SMTP delivery, or every required email record. Nothing is changed."), style = MaterialTheme.typography.bodySmall)
                if (claims == null) {
                    if (notice == null) CircularProgressIndicator()
                    else TextButton(onClick = { reload++ }) { Text(localized("Try again")) }
                } else if (claims?.isEmpty() == true) {
                    Text(localized("Verify a domain in DNS settings before checking its records."))
                } else {
                    var menu by remember { mutableStateOf(false) }
                    TextButton(onClick = { menu = true }, enabled = operation == null) {
                        Text(claims?.firstOrNull { it.id == claimID }?.apex.orEmpty())
                    }
                    DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                        claims.orEmpty().forEach { claim -> DropdownMenuItem(text = { Text(claim.apex) }, onClick = {
                            claimID = claim.id; menu = false; edited()
                        }) }
                    }
                    OutlinedTextField(name, { name = it; edited() }, label = { Text(localized("Record name")) }, enabled = operation == null)
                    SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                        val recordTypes = listOf("TXT", "CNAME", "MX")
                        recordTypes.forEachIndexed { index, option ->
                            SegmentedButton(selected = type == option, onClick = { type = option; edited() },
                                shape = SegmentedButtonDefaults.itemShape(index, recordTypes.size),
                                label = { Text(option) }, enabled = operation == null)
                        }
                    }
                    OutlinedTextField(value, { value = it; edited() }, label = { Text(localized("Value")) }, enabled = operation == null, maxLines = 6)
                    if (type == "MX") OutlinedTextField(priority, { priority = it; edited() }, label = { Text(localized("Priority (MX only)")) }, enabled = operation == null)
                    Button(onClick = { check() }, enabled = operation == null && name.length in 1..253 && value.toByteArray().size in 1..4080 &&
                        (type != "MX" || priority.toIntOrNull()?.let { it in 0..65535 } == true), modifier = Modifier.testTag("check-email-dns")) { Text(localized("Check email DNS")) }
                }
                if (operation != null) CircularProgressIndicator()
                notice?.let { Text(it, modifier = Modifier.testTag("email-dns-result")) }
            }
        }
    }
}
