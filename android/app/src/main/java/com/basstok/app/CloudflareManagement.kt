package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.basstok.app.model.CloudflareAuthorizationState
import com.basstok.app.model.CloudflareReturn
import com.basstok.app.model.CloudflareDnsAssignment
import com.basstok.app.model.CloudflareDnsUpdateOperation
import com.basstok.app.model.CloudflareDnsRecordInput
import com.basstok.app.model.CloudflareRecordDraft
import com.basstok.app.model.DnsClaimState
import com.basstok.app.model.NativeDnsHandoff
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CloudflareManagementPanel(connection: CloudflareConnection, close: () -> Unit,
    returned: CloudflareReturn? = null, founderPreview: Boolean = false,
    openBrowser: ((String) -> Unit)? = null) {
    val state by connection.presentation.collectAsState()
    val scope = rememberCoroutineScope()
    var editing by remember(connection) { mutableStateOf<CloudflareDnsAssignment?>(null) }
    var deleting by remember(connection) { mutableStateOf<CloudflareDnsAssignment?>(null) }
    var creating by remember(connection) { mutableStateOf(false) }
    val browser = LocalUriHandler.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(connection) { connection.refresh() }
    LaunchedEffect(state.nativePrepared) { if (state.nativePrepared) close() }
    LaunchedEffect(returned) { if (returned != null) connection.returned(returned) }
    DisposableEffect(connection, lifecycle) {
        var departed = false
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) departed = true
            if (event == Lifecycle.Event.ON_RESUME && departed) {
                departed = false
                scope.launch { connection.returned() }
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(topBar = { TopAppBar(title = { Text(localized("Cloudflare")) }, navigationIcon = {
            IconButton(onClick = close) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
        }) }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
                Column(Modifier.widthIn(max = 720.dp).fillMaxWidth().fillMaxHeight()
                    .verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text(connection.claim.apex, style = MaterialTheme.typography.titleLarge)
                    Text(localized("Connecting Cloudflare does not publish DNS records or change email routing."))
                    if (founderPreview) Text(localized("Founder preview: activate Admin access before connecting Cloudflare."))
                    if (state.busy) CircularProgressIndicator(Modifier.testTag("cloudflare-loading"))
                    state.notice?.let { Text(localized(it), modifier = Modifier.testTag("cloudflare-notice")) }
                    val status = state.status
                    val certificatePending = status?.certificateValidationPending == true || state.inspection?.certificateValidationPending == true
                    if (certificatePending) Text(localized("A certificate check is pending. DNS changes are paused. Refresh to check progress."),
                        modifier = Modifier.testTag("cloudflare-certificate-pending"))
                    Text(localized(when {
                        status?.nativeDns == NativeDnsHandoff.Complete -> "Not connected"
                        status == null || !status.available -> "Connection unavailable"
                        status.connected -> "Connected"
                        else -> "Not connected"
                    }), style = MaterialTheme.typography.titleMedium, modifier = Modifier.testTag("cloudflare-status"))
                    TextButton(onClick = { scope.launch { connection.refresh() } }, enabled = !state.busy,
                        modifier = Modifier.testTag("cloudflare-refresh")) { Text(localized("Read current status")) }
                    if (status != null) {
                        if (status.nativeDnsActive) {
                            Text(localized("DNS is managed by Basstok."))
                            Text(localized(if (status.nativeDns == NativeDnsHandoff.CleanupRequired)
                                "Disconnect saved Cloudflare access to finish cleanup. Records at Cloudflare are not deleted."
                                else "Saved Cloudflare access is cleared. Basstok DNS is unchanged."),
                                modifier = Modifier.testTag("cloudflare-native-handoff"))
                        }
                        if (status.revocationPending) Text(localized("Provider cleanup is pending. Your saved Cloudflare access is disabled."))
                        if (!status.nativeDnsActive && status.authorization?.state == CloudflareAuthorizationState.AwaitingProvider)
                            Text(localized("Return to Basstok"))
                        if (state.canFinish) Button(onClick = { scope.launch { connection.finish() } }, enabled = !state.busy,
                            modifier = Modifier.testTag("cloudflare-finish")) { Text(localized("Finish connecting")) }
                        if ((!status.connected || status.authorization != null) && !status.revocationPending && status.available && !status.nativeDnsActive) {
                            Button(onClick = { scope.launch { connection.connect(openBrowser ?: browser::openUri) } }, enabled = !state.busy,
                                modifier = Modifier.testTag("cloudflare-connect")) { Text(localized("Connect Cloudflare")) }
                        }
                        if (status.connected && !status.revocationPending && status.available && !status.nativeDnsActive) {
                            Text(localized(if (state.ownershipVerified) "Domain ownership verified" else "Waiting for domain verification"),
                                modifier = Modifier.testTag("cloudflare-ownership"))
                            if (!state.ownershipVerified) {
                                Text(localized("Your connection is saved. Verify this domain to finish setup; Basstok adds only its ownership TXT record."))
                                SelectionContainer { Column {
                                    Text(connection.claim.verificationRecord)
                                    Text("TXT")
                                    Text(connection.claim.verificationValue)
                                } }
                                OutlinedButton(onClick = { scope.launch { connection.verifyOwnership() } }, enabled = !state.busy,
                                    modifier = Modifier.testTag("cloudflare-verify")) { Text(localized("Verify with Cloudflare")) }
                            }
                            if (state.ownershipVerified) OutlinedButton(onClick = { scope.launch { connection.inspectDns() } }, enabled = !state.busy,
                                modifier = Modifier.testTag("cloudflare-inspect")) { Text(localized("Inspect DNS records")) }
                            if (connection.claim.state == DnsClaimState.Verified) OutlinedButton(
                                onClick = { scope.launch { connection.previewNativeDns() } },
                                enabled = !state.busy && !status.certificateValidationPending) { Text(localized("Copy DNS to Basstok")) }
                        }
                        if (status.connected || status.revocationPending || status.authorization != null || status.nativeDns == NativeDnsHandoff.CleanupRequired) {
                            OutlinedButton(onClick = { scope.launch { connection.disconnectAccess() } }, enabled = !state.busy,
                                modifier = Modifier.testTag("cloudflare-disconnect")) {
                                Text(localized(if (status.revocationPending) "Finish disconnecting" else "Disconnect Cloudflare"))
                            }
                        }
                    }
                    state.nativePreview?.let { preview ->
                        Text(localized("Review copied DNS records"), style = MaterialTheme.typography.titleMedium)
                        Text(localized("All supported records are copied, including email records. Basstok replaces nameserver and SOA records; automatic TTL becomes 300 seconds. Stop external DNS edits, remove any registrar DS record, and review before saving. Change registrar nameservers only after saving. Cloudflare services are not transferred."))
                        preview.zone.records.forEach { DnsRecordSummary(it, complete = true) }
                        Button(onClick = { scope.launch { connection.prepareNativeDns() } }, enabled = !state.busy) {
                            Text(localized("Save DNS records"))
                        }
                    }
                    state.inspection?.let { inspection ->
                        val native = connection.claim.state == DnsClaimState.Prepared || connection.claim.state == DnsClaimState.Published
                        if (native) Text(localized("Provider records are read-only while DNS is prepared or published."))
                        val pending = native || certificatePending || inspection.pendingCreation != null || inspection.assignments.any { it.pendingUpdate != null }
                        Column(Modifier.testTag("cloudflare-records"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Text(localized("DNS records"), style = MaterialTheme.typography.titleMedium)
                            Text(localized("Assign only records Basstok should manage. Assignment alone does not change DNS."))
                            if (inspection.pendingCreation != null) {
                                val creation = inspection.pendingCreation
                                Text(localized("Creation not confirmed. Check its outcome before making another change."))
                                Text("${creation.record.type} · ${creation.record.name}")
                                Text(creation.record.content)
                                OutlinedButton(onClick = { scope.launch { connection.checkCreation(creation) } }, enabled = !state.busy && !certificatePending) {
                                    Text(localized("Check creation"))
                                }
                            } else if (!pending && inspection.records.size < 100 && inspection.assignments.size < 100) {
                                OutlinedButton(onClick = { creating = true }, enabled = !state.busy) { Text(localized("Add record")) }
                            }
                            if (inspection.records.isEmpty()) Text(localized("No DNS records found."))
                            inspection.records.forEach { record ->
                                SelectionContainer { Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                    Text("${record.type} · ${record.name}", style = MaterialTheme.typography.titleSmall)
                                    Text(record.content)
                                    Text("${localized("TTL (seconds)")} ${if (record.ttl == 1) localized("Automatic") else record.ttl}")
                                    record.priority?.let { Text("${localized("Priority")} $it") }
                                    if (record.proxied == true) Text(localized("Proxied"))
                                } }
                                if (!pending && inspection.assignments.none { it.record.id == record.id }) {
                                    OutlinedButton(onClick = { scope.launch { connection.assignDns(record) } }, enabled = !state.busy) {
                                        Text(localized("Assign to Basstok"))
                                    }
                                }
                                HorizontalDivider()
                            }
                            if (inspection.assignments.isNotEmpty()) {
                                Text(localized("Assigned to Basstok"), style = MaterialTheme.typography.titleMedium)
                                Text(localized("Only Basstok should edit assigned records. Unassigned records remain untouched."))
                                inspection.assignments.forEach { assigned ->
                                    Text("${assigned.record.type} · ${assigned.record.name}", style = MaterialTheme.typography.titleSmall)
                                    Text(assigned.record.content)
                                    if (assigned.pendingUpdate != null) {
                                        Text(localized(if (assigned.pendingUpdate.operation == CloudflareDnsUpdateOperation.Delete)
                                            "Deletion not confirmed. Check its outcome before making another change."
                                            else "Update not confirmed. Check its outcome before making another change."))
                                        Text(assigned.pendingUpdate.record.content)
                                        Text("${localized("TTL (seconds)")} ${if (assigned.pendingUpdate.record.ttl == 1) localized("Automatic") else assigned.pendingUpdate.record.ttl}")
                                        assigned.pendingUpdate.record.priority?.let { Text("${localized("Priority")} $it") }
                                        if (assigned.pendingUpdate.record.proxied == true) Text(localized("Proxied"))
                                        OutlinedButton(onClick = { scope.launch { connection.reconcileDns(assigned) } }, enabled = !state.busy && !certificatePending) {
                                            Text(localized("Check update"))
                                        }
                                    } else if (!assigned.matches) Text(localized("Changed or missing in Cloudflare. Release this assignment before assigning the current record."))
                                    if (!pending) {
                                        if (assigned.matches) OutlinedButton(onClick = { editing = assigned }, enabled = !state.busy) { Text(localized("Edit record")) }
                                        if (assigned.matches && (assigned.record.type != "NS" || assigned.record.name != connection.claim.apex))
                                            TextButton(onClick = { deleting = assigned }, enabled = !state.busy) { Text(localized("Delete record")) }
                                        OutlinedButton(onClick = { scope.launch { connection.releaseDns(assigned.id) } }, enabled = !state.busy) {
                                            Text(localized("Release assignment"))
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Text(localized("Revoke the application’s authorization in Cloudflare to remove provider-wide access."))
                    TextButton(onClick = {
                        (openBrowser ?: browser::openUri)("https://dash.cloudflare.com/?to=%2Fprofile%2Faccess-management%2Fauthorization")
                    }, modifier = Modifier.testTag("cloudflare-provider-access")) { Text(localized("Cloudflare")) }
                }
            }
        }
    }
    deleting?.let { assigned ->
        AlertDialog(onDismissRequest = { deleting = null }, title = { Text(localized("Delete record")) },
            text = { Text("${assigned.record.type} · ${assigned.record.name}\n\n${localized("Delete this DNS record? Services using it may stop working.")}") },
            confirmButton = { TextButton(onClick = {
                deleting = null
                scope.launch { connection.deleteDns(assigned) }
            }, enabled = !state.busy, modifier = Modifier.testTag("cloudflare-delete-confirm")) { Text(localized("Delete record")) } },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text(localized("Cancel")) } })
    }
    editing?.let { assigned ->
        CloudflareRecordEditor(assigned, connection.claim.apex, close = { editing = null }) { record ->
            editing = null
            scope.launch { connection.updateDns(assigned, record.record(assigned.record.id)) }
        }
    }
    if (creating) {
        CloudflareRecordEditor(null, connection.claim.apex, close = { creating = false }) { record ->
            creating = false
            scope.launch { connection.createDns(record) }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CloudflareRecordEditor(assigned: CloudflareDnsAssignment?, apex: String, close: () -> Unit, save: (CloudflareDnsRecordInput) -> Unit) {
    var draft by remember(assigned?.id, assigned?.revision) { mutableStateOf(assigned?.let { CloudflareRecordDraft(it.record) } ?: CloudflareRecordDraft(apex)) }
    var advanced by remember { mutableStateOf(false) }
    var invalid by remember { mutableStateOf(false) }
    var choosingType by remember { mutableStateOf(false) }
    val creating = assigned == null
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(topBar = { TopAppBar(title = { Text(localized(if (creating) "Add record" else "Edit record")) }, navigationIcon = {
            IconButton(onClick = close, modifier = Modifier.testTag("cloudflare-edit-back")) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
        }, actions = {
            TextButton(onClick = {
                val record = runCatching {
                    draft.input().validated(apex).also { require(!(creating && it.type == "NS" && it.name == apex)) }
                }.getOrNull()
                if (record == null) invalid = true else save(record)
            }, modifier = Modifier.testTag("cloudflare-edit-save")) { Text(localized("Save")) }
        }) }) { padding ->
            Column(Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (creating) {
                    Text(localized("New records are published immediately and assigned to Basstok."))
                    Box {
                        TextButton(onClick = { choosingType = true }) { Text("${localized("Record type")} · ${draft.type}") }
                        DropdownMenu(expanded = choosingType, onDismissRequest = { choosingType = false }) {
                            listOf("TXT", "A", "AAAA", "CNAME", "MX", "CAA", "NS").forEach { type ->
                                DropdownMenuItem(text = { Text(type) }, onClick = { draft = draft.copy(type = type); choosingType = false })
                            }
                        }
                    }
                    OutlinedTextField(draft.name, { draft = draft.copy(name = it) }, label = { Text(localized("Name")) },
                        modifier = Modifier.fillMaxWidth().testTag("cloudflare-create-name"))
                } else Text("${draft.type} · ${draft.name}")
                if (draft.type == "CAA") {
                    OutlinedTextField(draft.flags, { draft = draft.copy(flags = it) }, label = { Text(localized("Flags")) })
                    OutlinedTextField(draft.tag, { draft = draft.copy(tag = it) }, label = { Text(localized("Tag")) })
                    OutlinedTextField(draft.value, { draft = draft.copy(value = it) }, label = { Text(localized("Value")) })
                } else OutlinedTextField(draft.content, { draft = draft.copy(content = it) }, label = { Text(localized("Value")) },
                    readOnly = !creating && draft.type == "NS" && draft.name == apex,
                    modifier = Modifier.fillMaxWidth().testTag("cloudflare-edit-content"))
                if (draft.type == "MX") OutlinedTextField(draft.priority, { draft = draft.copy(priority = it) }, label = { Text(localized("Priority")) })
                TextButton(onClick = { advanced = !advanced }) { Text(localized("Advanced")) }
                if (advanced) {
                    OutlinedTextField(draft.ttl, { draft = draft.copy(ttl = it) }, label = { Text(localized("TTL (seconds)")) })
                    Text(localized("Use 1 for automatic TTL."))
                    if (draft.type in listOf("A", "AAAA", "CNAME")) Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(draft.proxied, { draft = draft.copy(proxied = it) }); Text(localized("Proxied"))
                    }
                }
                if (invalid) Text(localized("Check the DNS record values."), color = MaterialTheme.colorScheme.error)
            }
        }
    }
}
