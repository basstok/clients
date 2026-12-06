package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.basstok.app.model.Member
import com.basstok.app.model.Account
import com.basstok.app.model.SystemLabel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

// Engine supplies admission. This
// foreground screen owns no cached authority and every mutation is rechecked.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CommunityManagementScreen(model: BasstokViewModel, openApps: () -> Unit, close: () -> Unit) {
    val epoch by model.sessionEpoch.collectAsState()
    var account by remember(epoch) { mutableStateOf<Account?>(null) }
    var name by remember(epoch) { mutableStateOf("") }
    var members by remember(epoch) { mutableStateOf<List<Member>>(emptyList()) }
    var nextOffset by remember(epoch) { mutableStateOf<Long?>(null) }
    var selectedMember by remember(epoch) { mutableStateOf<String?>(null) }
    var error by remember(epoch) { mutableStateOf<String?>(null) }
    var saving by remember { mutableStateOf(false) }
    var showStorage by remember(epoch) { mutableStateOf(false) }
    var showEmail by remember(epoch) { mutableStateOf(false) }
    var showDomains by remember(epoch) { mutableStateOf(false) }
    var showDeletion by remember(epoch) { mutableStateOf(false) }
    var deletionName by remember(epoch) { mutableStateOf("") }
    var confirmDeletion by remember(epoch) { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current

    suspend fun refresh(offset: Long = 0) {
        account = null
        members = emptyList()
        error = null
        try {
            val value = model.managedAccount()
            val page = model.managedMembers(offset)
            account = value
            name = value.name
            members = page.items
            nextOffset = page.nextOffset
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { error = localized("Administration is unavailable. Check your access and try again.") }
    }
    fun change(operation: suspend () -> Unit) {
        saving = true
        scope.launch {
            try { operation(); refresh() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                refresh()
                error = localized("Couldn’t save that change. Check your access and try again.")
            } finally { saving = false }
        }
    }
    LaunchedEffect(epoch) { refresh() }
    Dialog(onDismissRequest = { if (!saving) close() }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Scaffold(topBar = {
            TopAppBar(title = { Text(localized("Administration")) }, navigationIcon = {
                IconButton(onClick = close, enabled = !saving, modifier = Modifier.testTag("close-administration")) { Icon(painterResource(R.drawable.ms_arrow_back), localized("Back")) }
            })
        }) { padding ->
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 720.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                error?.let {
                    Text(it, color = MaterialTheme.colorScheme.error)
                    TextButton(onClick = { scope.launch { refresh() } }, enabled = !saving) { Text(localized("Try again")) }
                }
                val community = account
                if (community == null && error == null) CircularProgressIndicator()
                if (community != null) {
                    OutlinedTextField(name, { name = it }, label = { Text(localized("Community name")) }, enabled = !saving,
                        modifier = Modifier.fillMaxWidth().testTag("community-name"))
                    if (name != community.name) Button(
                        onClick = { keyboard?.hide(); change { model.renameCommunity(name) } },
                        enabled = !saving && name.isNotBlank(), modifier = Modifier.testTag("save-community-name"),
                    ) { Text(localized("Save")) }
                    ManagementChoice(localized("Who can access"), community.systemLabels.firstOrNull(), listOf(
                        null to localized("Public"), SystemLabel.MembersOnly to localized("Members"),
                        SystemLabel.SupportersOnly to localized("Supporters and team"), SystemLabel.TeamOnly to localized("Team"),
                    ), !saving) { label -> change { model.setCommunityAudience(label) } }
                    HorizontalDivider()
                    Text(localized("Members"), style = MaterialTheme.typography.titleMedium)
                    members.forEach { member ->
                        TextButton(onClick = { selectedMember = if (selectedMember == member.id) null else member.id }, enabled = !saving,
                            modifier = Modifier.testTag("manage-member-${member.id}")) {
                            MemberAvatar(member.displayName, member.id, model)
                            Spacer(Modifier.width(12.dp))
                            Text(member.displayName)
                        }
                        if (selectedMember == member.id) {

                            ManagementChoice(localized("Role"), member.systemLabels.firstOrNull { it != SystemLabel.Supporter }, listOf(
                                null to localized("Member"), SystemLabel.Team to localized("Team"), SystemLabel.Moderator to localized("Moderator"), SystemLabel.Manager to localized("Admin"),
                            ), !saving) { label -> change { model.setMemberRole(member.id, label) } }
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                                Text(localized("Supporter"))
                                Switch(SystemLabel.Supporter in member.systemLabels,
                                    { value -> change { model.setMemberSupporter(member.id, value) } }, enabled = !saving)
                            }
                        }
                    }
                    nextOffset?.let { offset -> TextButton(onClick = { scope.launch { refresh(offset) } }, enabled = !saving) { Text(localized("More members")) } }
                    HorizontalDivider()
                    TextButton(onClick = openApps, enabled = !saving) { Text(localized("Apps")) }
                    TextButton(onClick = { showStorage = true }, modifier = Modifier.testTag("manage-storage")) { Text(localized("Data and storage")) }
                    TextButton(onClick = { showEmail = true }, modifier = Modifier.testTag("manage-email")) { Text(localized("Community email")) }
                    TextButton(onClick = { showDomains = true }, modifier = Modifier.testTag("manage-domains")) { Text(localized("Domains")) }
                    val pauseLabel = localized("Pause notifications")
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
                        Text(pauseLabel, modifier = Modifier.weight(1f))
                        Switch(community.notificationsPaused,
                            { value -> change { model.setNotificationsPaused(value) } }, enabled = !saving,
                            modifier = Modifier.testTag("pause-notifications").semantics { contentDescription = pauseLabel })
                    }
                    Text(localized("Paused activity will not be sent later. Sign-in and recovery email remain available."),
                        color = MaterialTheme.colorScheme.onSurfaceVariant)

                    HorizontalDivider()
                    TextButton(onClick = { showDeletion = !showDeletion }, enabled = !saving,
                        modifier = Modifier.testTag("delete-community-disclosure")) {
                        Text(localized("Delete community"), color = MaterialTheme.colorScheme.error)
                    }
                    if (showDeletion) {
                        Text(localized("Permanently delete all members, posts, comments, messages and media. This cannot be undone."))
                        Text(localized("Access ends immediately. Stored data is removed in the background. Independent backups are not deleted."))
                        Text(community.name, style = MaterialTheme.typography.titleMedium)
                        OutlinedTextField(deletionName, { deletionName = it }, enabled = !saving,
                            label = { Text(localized("Type the community name to confirm")) },
                            modifier = Modifier.fillMaxWidth().testTag("delete-community-name"))
                        Button(onClick = { confirmDeletion = true }, enabled = !saving && deletionName == community.name,
                            colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
                            modifier = Modifier.testTag("delete-community")) { Text(localized("Permanently delete community")) }
                    }
                }
            }
            }
        }
    }
    if (showStorage) key(epoch) {
        StorageManagementScreen(model, close = { showStorage = false })
    }
    if (showEmail) key(epoch) { EmailManagementScreen(model, close = { showEmail = false }) }
    if (showDomains) key(epoch) { DnsManagementScreen(model, close = { showDomains = false }) }
    if (confirmDeletion) AlertDialog(onDismissRequest = { confirmDeletion = false },
        title = { Text(localized("Permanently delete community")) },
        text = { Text(localized("Permanently delete all members, posts, comments, messages and media. This cannot be undone.")) },
        confirmButton = { TextButton(onClick = {
            confirmDeletion = false
            saving = true
            scope.launch {
                try { model.deleteCommunity(deletionName); close() }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { error = localized("Couldn’t save that change. Check your access and try again.") }
                finally { saving = false }
            }
        }) { Text(localized("Permanently delete community"), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { confirmDeletion = false }) { Text(localized("Cancel")) } })
}


@Composable
private fun <T> ManagementChoice(title: String, selected: T, choices: List<Pair<T, String>>, enabled: Boolean, change: (T) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Column {
        Text(title, style = MaterialTheme.typography.labelLarge)
        Box {
            OutlinedButton(onClick = { expanded = true }, enabled = enabled) { Text(choices.first { it.first == selected }.second) }
            DropdownMenu(expanded, { expanded = false }) {
                choices.forEach { (label, name) -> DropdownMenuItem(text = { Text(name) }, onClick = { expanded = false; change(label) }) }
            }
        }
    }
}
