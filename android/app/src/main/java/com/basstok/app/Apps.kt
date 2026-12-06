package com.basstok.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.basstok.app.api.ApiFailure
import com.basstok.app.model.ManagedApp
import com.basstok.app.model.ManagedAppCatalog
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun AppIcon(id: String, large: Boolean = false) {
    val (icon, tint) = when (id) {
        "welcome-guide" -> painterResource(R.drawable.ms_waving_hand) to MaterialTheme.colorScheme.tertiary
        "help-desk" -> painterResource(R.drawable.ms_support_agent) to MaterialTheme.colorScheme.primary
        "quick-polls" -> painterResource(R.drawable.ms_bar_chart) to MaterialTheme.colorScheme.secondary
        "discussion-closeout" -> painterResource(R.drawable.ms_checklist) to MaterialTheme.colorScheme.tertiary
        "community-favorites" -> painterResource(R.drawable.ms_star) to MaterialTheme.colorScheme.secondary
        else -> painterResource(R.drawable.ms_extension) to MaterialTheme.colorScheme.primary
    }
    Box(Modifier.size(if (large) 64.dp else 48.dp).background(tint.copy(alpha = 0.12f), RoundedCornerShape(14.dp)),
        contentAlignment = Alignment.Center) {
        Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(if (large) 32.dp else 26.dp))
    }
}

// Catalog and consent stay foreground-only, scoped to this account's screen.
// The server supplies permissions and validates every installation mutation.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AppsScreen(model: BasstokViewModel, close: () -> Unit) {
    var catalog by remember { mutableStateOf<ManagedAppCatalog?>(null) }
    var selection by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var loading by remember { mutableStateOf(true) }
    var saving by remember { mutableStateOf(false) }
    var reload by remember { mutableIntStateOf(0) }
    var confirmsRemoval by remember { mutableStateOf(false) }
    var responsibleName by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    val app = catalog?.items?.firstOrNull { it.id == selection }
    var welcomeMessage by remember(selection, app?.welcomeMessage) { mutableStateOf(app?.welcomeMessage.orEmpty()) }
    val back = { if (!saving) { if (selection != null) selection = null else close() } }

    suspend fun refresh() {
        loading = true
        error = null
        try { catalog = model.officialApps() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (failure is ApiFailure && failure.status in listOf(401, 403, 404)) {
                catalog = null
                selection = null
            }
            error = if (failure is ApiFailure) failure.message else localized("Couldn’t load Apps. Try again.")
        } finally { loading = false }
    }
    LaunchedEffect(reload) { refresh() }
    LaunchedEffect(Unit) {
        try { responsibleName = model.currentMemberProfile().displayName }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { responsibleName = null }
    }

    fun change(installed: Boolean) {
        val chosen = app ?: return
        if (saving) return
        saving = true
        error = null
        scope.launch {
            try {
                model.setOfficialApp(chosen, installed,
                    welcomeMessage.takeIf { installed && chosen.id == "welcome-guide" })
                selection = null
                refresh()
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (failure is ApiFailure && failure.status in listOf(401, 403, 404)) {
                    catalog = null
                    selection = null
                }
                error = if (failure is ApiFailure) failure.message else localized("Couldn’t confirm this change. Try again.")
            } finally { saving = false }
        }
    }

    Dialog(onDismissRequest = back, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        BackHandler(onBack = back)
        Scaffold(topBar = {
            TopAppBar(title = { Text(if (app == null) localized("Apps") else localized("App")) }, navigationIcon = {
                IconButton(onClick = back, enabled = !saving) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
            })
        }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
                LazyColumn(Modifier.widthIn(max = 720.dp).fillMaxSize().testTag("app-body"),
                    contentPadding = PaddingValues(20.dp), verticalArrangement = Arrangement.spacedBy(20.dp)) {
                    if (loading) item { LinearProgressIndicator(Modifier.fillMaxWidth()) }
                    error?.let { message -> item {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Text(message, color = MaterialTheme.colorScheme.error)
                            TextButton(onClick = { reload++ }, enabled = !saving && !loading) { Text(localized("Try again")) }
                        }
                    } }
                    if (catalog?.available == false) item {
                        Text(localized("Apps are temporarily unavailable. You can still uninstall an installed App."), color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    if (app == null) {
                        items(catalog?.items.orEmpty(), key = { it.id }) { item ->
                            ListItem(
                                headlineContent = { Text(item.name) }, supportingContent = { Text(item.description) },
                                leadingContent = { AppIcon(item.id) },
                                trailingContent = { Icon(painterResource(R.drawable.ms_navigate_next), null) },
                                modifier = Modifier.clickable { selection = item.id }.testTag("app-${item.id}"),
                            )
                        }
                    } else {
                        item {
                            Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.Top) {
                                AppIcon(app.id, large = true)
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                    Text(app.name, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                                    Text(app.description, style = MaterialTheme.typography.bodyLarge)
                                }
                            }
                        }
                        if (app.id == "welcome-guide") item {
                            if (app.enabled) {
                                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Text(localized("Welcome message"), style = MaterialTheme.typography.titleSmall)
                                    Text(app.welcomeMessage ?: localized("Available when Apps reconnect."))
                                    Text(localized("To change this message, uninstall and install again."), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            } else {
                                OutlinedTextField(welcomeMessage, { if (it.toByteArray(Charsets.UTF_8).size <= 2048) welcomeMessage = it },
                                    label = { Text(localized("Welcome message")) }, minLines = 3, maxLines = 8,
                                    enabled = !saving, modifier = Modifier.fillMaxWidth().testTag("app-welcome-message"))
                            }
                        }
                        item {
                            Button(onClick = { if (app.enabled) confirmsRemoval = true else change(true) },
                                enabled = !saving && (app.enabled || catalog?.available == true) &&
                                    (app.enabled || app.id != "welcome-guide" || welcomeMessage.isNotBlank()),
                                modifier = Modifier.fillMaxWidth().testTag("app-install")) {
                                if (saving) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                                else Text(if (app.enabled) localized("Uninstall") else localized("Install"))
                            }
                        }
                        item {
                            Surface(modifier = Modifier.fillMaxWidth(), color = MaterialTheme.colorScheme.surfaceContainer, shape = RoundedCornerShape(16.dp)) {
                                Text(buildString {
                                    append(localized("Acts on behalf of you"))
                                    responsibleName?.let { append(" ($it)") }
                                    append(", within your current access. ")
                                    append(app.permissions.joinToString(" "))
                                    app.contentLabelName?.let { append(" " + localized("For posts labeled {0}.", it)) }
                                    append(" " + localized("Uninstalling revokes its access. Previous contributions stay."))
                                }, modifier = Modifier.padding(16.dp),
                                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }
                }
            }
        }
        if (confirmsRemoval) AlertDialog(onDismissRequest = { confirmsRemoval = false },
            title = { Text(localized("Uninstall {0}?", app?.name.orEmpty())) },
            text = { Text(localized("Its access will be revoked. Posts and messages already created remain in your community.")) },
            confirmButton = { TextButton(onClick = { confirmsRemoval = false; change(false) }) { Text(localized("Uninstall")) } },
            dismissButton = { TextButton(onClick = { confirmsRemoval = false }) { Text(localized("Keep installed")) } })
    }
}
