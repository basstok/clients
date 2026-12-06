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
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.basstok.app.api.ApiFailure
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch


@Composable
internal fun DnsManagementScreen(model: BasstokViewModel, close: () -> Unit) {
    val epoch by model.sessionEpoch.collectAsState()
    val account by model.state.collectAsState()
    val returned by model.cloudflareReturn.collectAsState()
    key(epoch) {
        DnsManagementPanel(model::dnsState, model::createDnsClaim, model::verifyDnsClaim, model::saveDns, model::cancelDnsClaim, close,
            founderPreview = account.accountSafety?.pendingInitialFounder == true,
            cloudflare = model::cloudflareConnection, returned = returned, lookup = model::domainAvailability, publish = model::publishDns)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DnsManagementPanel(load: suspend () -> DnsState, create: suspend (String) -> Unit,
    verify: suspend (DnsClaim) -> Unit, save: suspend (DnsDraft) -> Unit, cancel: suspend (DnsClaim) -> Unit,
    close: () -> Unit, founderPreview: Boolean = false,
    cloudflare: ((DnsClaim) -> CloudflareConnection)? = null, returned: CloudflareReturn? = null,
    lookup: (suspend (String) -> DomainAvailability)? = null, publish: (suspend (DnsZone) -> Unit)? = null) {
    var connection by remember { mutableStateOf<CloudflareConnection?>(null) }
    var state by remember { mutableStateOf<DnsState?>(null) }
    var draft by remember { mutableStateOf<DnsDraft?>(null) }
    var apex by remember { mutableStateOf("") }
    var availability by remember { mutableStateOf<DomainAvailability?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var blocked by remember { mutableStateOf(false) }
    var review by remember { mutableStateOf(false) }
    var editing by remember { mutableStateOf<Int?>(null) }
    var cancellation by remember { mutableStateOf<DnsClaim?>(null) }
    var refresh by remember { mutableIntStateOf(0) }
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    fun beginDraft(createDraft: () -> DnsDraft) {
        try { draft = createDraft() }
        catch (_: IllegalArgumentException) { error = localized("DNS draft exceeds the record or 1 MiB request limit.") }
    }
    suspend fun read() {
        state = null
        availability = null
        cancellation = null
        try { state = load() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (failure is ApiFailure && failure.status in listOf(401, 403)) {
                draft = null; editing = null; review = false; apex = ""
            }
            error = when ((failure as? ApiFailure)?.status) {
                401 -> localized("Your session expired. Sign in again to manage DNS.")
                403 -> localized("DNS administration access is no longer available.")
                else -> localized("DNS is unavailable. Reload to check your current access and saved records.")
            }
        }
    }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) { blocked = true; review = false; editing = null; cancellation = null }
            if (event == Lifecycle.Event.ON_START) refresh++
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val readGeneration = refresh
    LaunchedEffect(readGeneration) {
        if (readGeneration > 0 && !busy) { busy = true; try { read() } finally { busy = false } }
    }
    fun mutate(operation: suspend () -> Unit) {
        if (busy || state == null || blocked) return
        busy = true; error = null
        scope.launch {
            try { operation(); draft = null; editing = null; review = false; apex = ""; read() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (failure is ApiFailure && failure.status == 409 && failure.code == "dns_spf_conflict") {
                    review = false
                    error = localized("This name already has an SPF record. Edit that record to keep existing senders instead of adding another.")
                    return@launch
                }
                blocked = true; review = false; editing = null
                if (failure is ApiFailure && failure.status in listOf(401, 403)) { draft = null; apex = "" }
                error = if (failure is ApiFailure && failure.code == "dns_cancel_conflict")
                    localized("Only unused DNS setup can be cancelled. Release record assignments and finish disconnecting Cloudflare first.")
                    else localized("The change is not confirmed. Saved state was requested again. Review it, then discard the old draft and reload before a new attempt.")
                read()
            } finally { busy = false }
        }
    }
    connection?.let { selected ->
        CloudflareManagementPanel(selected, close = { connection = null; refresh++ }, returned = returned, founderPreview = founderPreview)
    }
    if (connection == null) Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val focus = LocalFocusManager.current
        val keyboard = LocalSoftwareKeyboardController.current
        Scaffold(topBar = { TopAppBar(title = { Text(localized("Domains")) }, navigationIcon = {
            IconButton(onClick = close) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
        }) }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 720.dp).fillMaxWidth().fillMaxHeight().imePadding().verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(localized("DNS hosting does not connect a website or activate HTTPS."))
                if (founderPreview) Text(localized("Founder preview: prepare records locally. Activate Admin access and explicitly retry before making a change."))
                error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.testTag("dns-error")) }
                if (busy) CircularProgressIndicator(Modifier.testTag("dns-loading"))
                if (blocked) Text(localized("This draft is read-only until you discard it and reload saved state."))
                TextButton(onClick = {
                    state = null; draft = null; editing = null; review = false; blocked = false; error = null; refresh++
                }, enabled = !busy, modifier = Modifier.testTag("dns-reload")) { Text(localized("Discard draft and reload")) }
                val current = state
                if (current != null) {
                    if (current.claims.isEmpty() && current.zones.isEmpty()) Text(localized("No domains added yet."))
                    if (draft == null) {
                        OutlinedTextField(apex, { if (it.length <= 245) { apex = it; availability = null } }, label = { Text(localized("Domain name")) },
                            singleLine = true, enabled = !busy && !blocked, modifier = Modifier.fillMaxWidth().testTag("dns-apex"))
                        Button(onClick = { mutate { create(apex) } }, enabled = !busy && !blocked && apex.length >= 3 && dnsName(apex) && current.claims.size < 4,
                            modifier = Modifier.testTag("dns-create")) { Text(localized("Request ownership")) }
                        if (lookup != null) {
                            TextButton(onClick = {
                                val domain = apex
                                focus.clearFocus(); keyboard?.hide()
                                busy = true; error = null; availability = null
                                scope.launch {
                                    try {
                                        val result = lookup(domain)
                                        if (domain == apex && !blocked) availability = result
                                    } catch (cancelled: CancellationException) { throw cancelled }
                                    catch (_: Exception) { error = localized("Domain lookup failed. Try again later.") }
                                    finally { busy = false }
                                }
                            }, enabled = !busy && !blocked && dnsName(apex), modifier = Modifier.testTag("domain-check-availability")) {
                                Text(localized("Check availability"))
                            }
                        }
                        availability?.let { result ->
                            Column(Modifier.testTag("domain-availability"), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                Text(localized(if (result.available) "Available to register" else "Unavailable to register"), style = MaterialTheme.typography.titleMedium)
                                if (result.premium != DomainPremium.No) Text(localized(if (result.premium == DomainPremium.Yes) "Premium domain" else "Premium status unknown"))
                                result.prices.forEach { price ->
                                    Text(if (price.years == 1) localized("1 year") else localized("{0} years", price.years))
                                    Text(localized("Registration") + ": " + price.currency + " " + price.registration)
                                    Text(localized("Renewal") + ": " + price.currency + " " + price.renewal)
                                }
                                Text(localized("Indicative prices only. Nothing is reserved or purchased."), style = MaterialTheme.typography.bodySmall)
                            }
                        }
                        current.claims.forEach { claim ->
                            HorizontalDivider()
                            Text(claim.apex, style = MaterialTheme.typography.titleMedium)
                            if (cloudflare != null) TextButton(onClick = { connection = cloudflare(claim) }, enabled = !busy,
                                modifier = Modifier.testTag("dns-cloudflare")) { Text(localized("Cloudflare")) }
                            Text(when (claim.state) {
                                DnsClaimState.Pending -> localized("Waiting for domain verification")
                                DnsClaimState.Verified -> localized("Domain ownership verified")
                                DnsClaimState.Prepared -> localized("DNS prepared; nameservers not confirmed")
                                DnsClaimState.Published -> localized("DNS hosting active")
                            }, modifier = Modifier.testTag("dns-claim-status"))
                            if (claim.state == DnsClaimState.Prepared) {
                                Text(localized("Records are served by Basstok. Set these nameservers at your registrar, then check them here. HTTPS and email setup are separate."))
                                current.nameservers.forEach { Text(it) }
                                val zone = current.zones.firstOrNull { it.id == claim.id }
                                if (zone != null && publish != null) TextButton(onClick = { mutate { publish(zone) } }, enabled = !busy && !blocked,
                                    modifier = Modifier.testTag("dns-check-nameservers")) { Text(localized("Check nameservers")) }
                            }
                            if (claim.state == DnsClaimState.Pending) {
                                Text(localized("Add this exact TXT record at your current DNS provider, then check ownership."))
                                SelectionContainer { Column { Text(claim.verificationRecord); Text("TXT"); Text(claim.verificationValue) } }
                                TextButton(onClick = { mutate { verify(claim) } }, enabled = !busy && !blocked) { Text(localized("Check ownership")) }
                            }
                            if (claim.state == DnsClaimState.Verified && current.nameservers.isNotEmpty() && current.zones.none { it.apex == claim.apex }) {
                                TextButton(onClick = { beginDraft { DnsDraft.publish(claim, current.nameservers) } }, enabled = !busy && !blocked,
                                    modifier = Modifier.testTag("dns-host")) { Text(localized("Host DNS with Basstok")) }
                            }
                            if (claim.state in listOf(DnsClaimState.Pending, DnsClaimState.Verified)) {
                                TextButton(onClick = { cancellation = claim }, enabled = !busy && !blocked,
                                    modifier = Modifier.testTag("dns-cancel")) { Text(localized("Cancel DNS setup")) }
                            }
                        }
                    }
                    current.zones.forEach { zone ->
                        HorizontalDivider()
                        Text(zone.apex, style = MaterialTheme.typography.titleMedium)
                        Text(if (zone.hosting == DnsHosting.Cloudflare) localized("Provider-managed by Cloudflare. Provider record editing is not available yet.") else localized("Saved native DNS records"))
                        zone.records.forEach { DnsRecordSummary(it) }
                        if (zone.hosting == DnsHosting.Native && draft == null) TextButton(onClick = { beginDraft { DnsDraft.edit(zone) } }, enabled = !busy && !blocked,
                            modifier = Modifier.testTag("dns-edit-zone")) { Text(localized("Edit DNS records")) }
                    }
                    draft?.let { proposed ->
                        HorizontalDivider()
                        Text(localized("Proposed DNS records"), style = MaterialTheme.typography.titleLarge)
                        Text(proposed.apex)
                        if (proposed.publication) {
                            Text(localized("Copy all existing records, including mail and verification records, then save them here before changing nameservers."))
                            proposed.records.mapNotNull { (it.data as? DnsData.NS)?.target }.forEach { Text(it) }
                        }
                        proposed.records.forEachIndexed { index, record ->
                            DnsRecordSummary(record, complete = review)
                            if (!review && !blocked) Row {
                                TextButton(onClick = { editing = index }, enabled = !busy && record.data !is DnsData.NS,
                                    modifier = Modifier.testTag("dns-edit-$index")) { Text(localized("Edit")) }
                                if (record.data !is DnsData.NS && record.data !is DnsData.SOA) TextButton(onClick = {
                                    draft = proposed.copy(records = proposed.records.filterIndexed { position, _ -> position != index })
                                }, enabled = !busy) { Text(localized("Remove")) }
                            }
                        }
                        if (!review) {
                            TextButton(onClick = { editing = proposed.records.size }, enabled = !busy && !blocked && proposed.records.size < 4096,
                                modifier = Modifier.testTag("dns-add")) { Text(localized("Add DNS record")) }
                            Button(onClick = { review = true }, enabled = !busy && !blocked,
                                modifier = Modifier.testTag("dns-review")) { Text(localized("Review complete record set")) }
                        } else {
                            Text(localized("This replaces the complete DNS record set. Only the records shown here will be retained."))
                            Button(onClick = { mutate { save(proposed) } }, enabled = !busy && !blocked,
                                modifier = Modifier.testTag("dns-save")) { Text(localized("Save DNS records")) }
                            TextButton(onClick = { review = false }, enabled = !busy) { Text(localized("Back to draft")) }
                        }
                    }
                }
            }
            }
        }
    }
    cancellation?.let { claim ->
        AlertDialog(onDismissRequest = { cancellation = null }, title = { Text(localized("Cancel DNS setup")) },
            text = { Text(claim.apex + "\n\n" + localized("This removes the unused DNS request, not your domain or provider records. Prepared or active DNS stays protected.")) },
            confirmButton = { TextButton(onClick = { cancellation = null; mutate { cancel(claim) } },
                modifier = Modifier.testTag("dns-confirm-cancel")) { Text(localized("Cancel DNS setup")) } },
            dismissButton = { TextButton(onClick = { cancellation = null }) { Text(localized("Back")) } })
    }
    val selected = editing
    val proposed = draft
    if (selected != null && proposed != null && !blocked) key(selected) {
        DnsRecordEditor(proposed.apex, proposed.records.getOrNull(selected), close = { editing = null }) { record ->
            val records = proposed.records.toMutableList()
            if (selected == records.size) records.add(record) else records[selected] = record
            try { draft = proposed.replacing(records); editing = null }
            catch (_: IllegalArgumentException) { error = localized("DNS draft exceeds the record or 1 MiB request limit."); editing = null }
        }
    }
}

@Composable
internal fun DnsRecordSummary(record: DnsRecord, complete: Boolean = false) {
    SelectionContainer {
        Column(Modifier.fillMaxWidth()) {
            Text("${record.owner} · ${record.data.type}", style = MaterialTheme.typography.titleSmall)
            val values = record.data.values
            val labels = dnsFieldLabels(record.data.type)
            values.take(if (complete || record.data is DnsData.TXT) values.size else 1).forEachIndexed { index, value ->
                val visible = dnsVisibleValue(value)
                Text(if (record.data is DnsData.TXT) "${localized("Character string")} ${index + 1}: «$visible»"
                    else if (complete) "${localized(labels.getOrElse(index) { "Character string" })}: $visible" else visible)
            }
            if (record.hasControlValues) Text(localized("This record contains control characters. It is preserved unchanged and cannot be edited here."))
            if (complete) Text("TTL: ${record.ttl}")
        }
    }
}

internal fun dnsFieldLabels(type: String): List<String> = when (type) {
    "A", "AAAA" -> listOf("IP address")
    "CNAME", "NS" -> listOf("Target name")
    "MX" -> listOf("Mail server name", "Preference")
    "TXT" -> listOf("Character string")
    "CAA" -> listOf("Value", "Tag", "Flags")
    "SOA" -> listOf("Primary nameserver", "DNS mailbox name", "Serial", "Refresh", "Retry", "Expire", "Minimum TTL")
    else -> error("Unsupported DNS type")
}

internal fun dnsFormRecord(owner: String, ttl: String, type: String, fields: List<String>): DnsRecord? = runCatching {
    val data = when (type) {
        "A" -> DnsData.A(fields[0]); "AAAA" -> DnsData.AAAA(fields[0]); "CNAME" -> DnsData.CNAME(fields[0])
        "MX" -> DnsData.MX(fields[1].toInt(), fields[0]); "TXT" -> DnsData.TXT(fields.toList())
        "CAA" -> DnsData.CAA(fields[2].toInt(), fields[1], fields[0])
        "NS" -> DnsData.NS(fields[0])
        "SOA" -> DnsData.SOA(fields[0], fields[1], fields[2].toLong(), fields[3].toLong(), fields[4].toLong(), fields[5].toLong(), fields[6].toLong())
        else -> error("Unsupported DNS type")
    }
    DnsRecord(owner, ttl.toLong(), data).also { require(it.valid()) }
}.getOrNull()

internal val DnsRecord.hasControlValues: Boolean get() = data.values.any { value -> value.any { it.isISOControl() } }

internal fun dnsVisibleValue(value: String): String = buildString {
    value.forEach { character ->
        if (character.isISOControl()) append("\\u").append(character.code.toString(16).padStart(4, '0'))
        else append(character)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DnsRecordEditor(apex: String, original: DnsRecord?, close: () -> Unit, accept: (DnsRecord) -> Unit) {
    var owner by remember { mutableStateOf(original?.owner ?: apex) }
    var ttl by remember { mutableStateOf((original?.ttl ?: 300).toString()) }
    var type by remember { mutableStateOf(original?.data?.type ?: "A") }
    var fields by remember { mutableStateOf(original?.data?.values ?: listOf("")) }
    var advanced by remember { mutableStateOf(false) }
    var types by remember { mutableStateOf(false) }
    val readonly = original?.hasControlValues == true
    val labels = dnsFieldLabels(type)
    val record = dnsFormRecord(owner, ttl, type, fields)
    val inZone = owner.removeSuffix(".").lowercase().let { it == apex || it.endsWith(".$apex") }
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(topBar = { TopAppBar(title = { Text(localized("DNS record")) }, navigationIcon = {
            IconButton(onClick = close) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
        }) }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 720.dp).fillMaxWidth().fillMaxHeight().imePadding().verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(localized("Use full DNS names, not @ or relative names. Values are preserved exactly."))
                if (readonly) Text(localized("This record contains control characters. It is preserved unchanged and cannot be edited here."))
                if (original == null) Box {
                    OutlinedButton(onClick = { types = true }) { Text(type) }
                    DropdownMenu(types, { types = false }) {
                        listOf("A", "AAAA", "CNAME", "MX", "TXT", "CAA").forEach { choice ->
                            DropdownMenuItem(text = { Text(choice) }, onClick = {
                                type = choice; fields = when (choice) { "MX" -> listOf("", "0"); "CAA" -> listOf("", "issue", "0"); else -> listOf("") }; types = false
                            })
                        }
                    }
                } else Text(type)
                OutlinedTextField(owner, { if (it.length <= 254) owner = it }, label = { Text(localized("Record name")) },
                    readOnly = readonly || type == "SOA" || type == "NS", singleLine = true, modifier = Modifier.fillMaxWidth())
                fields.forEachIndexed { index, value ->
                    val numeric = type == "MX" && index == 1 || type == "CAA" && index == 2 || type == "SOA" && index >= 2
                    if (!numeric || advanced) {
                        OutlinedTextField(if (readonly) dnsVisibleValue(value) else value, { changed ->
                            val limit = when (type) { "TXT" -> 255; "CAA" -> if (index == 0) 4096 else 255; else -> 254 }
                            if (changed.toByteArray(Charsets.UTF_8).size <= limit && changed.none { it.isISOControl() }) fields = fields.toMutableList().also { it[index] = changed }
                        }, label = { Text(localized(labels.getOrElse(index) { "Character string" })) }, readOnly = readonly || (type == "SOA" && index == 0),
                            modifier = Modifier.fillMaxWidth().testTag("dns-value-$index"))
                        if (type == "TXT" && fields.size > 1) TextButton(onClick = { fields = fields.filterIndexed { position, _ -> position != index } }, enabled = !readonly) { Text(localized("Remove character string")) }
                    }
                }
                if (type == "TXT") TextButton(onClick = { fields = fields + "" }, enabled = !readonly && fields.size < 16) { Text(localized("Add character string")) }
                TextButton(onClick = { advanced = !advanced }) { Text(localized("Timing and numeric fields")) }
                if (advanced) OutlinedTextField(ttl, { if (it.length <= 10) ttl = it }, label = { Text("TTL") }, readOnly = readonly, modifier = Modifier.fillMaxWidth())
                if (record == null || !inZone) Text(localized("Enter valid DNS values within this domain. Numeric fields have DNS-specific limits."))
                Button(onClick = { record?.let(accept) }, enabled = !readonly && record != null && inZone,
                    modifier = Modifier.testTag("dns-keep-record")) { Text(localized("Keep in draft")) }
                TextButton(onClick = close) { Text(localized("Cancel")) }
            }
            }
        }
    }
}
