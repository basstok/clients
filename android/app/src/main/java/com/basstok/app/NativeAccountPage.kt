package com.basstok.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.Image
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleStartEffect
import com.basstok.app.model.Account
import com.basstok.app.api.sponsoredCallerId
import com.basstok.app.model.AccountPhoneAction
import com.basstok.app.model.CallerIdChoice
import com.basstok.app.model.SponsoredCallerId
import com.basstok.app.model.Member
import com.basstok.app.model.MailboxProvider
import com.basstok.app.model.SystemLabel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

internal enum class AccountAddition { Gmail, Outlook, OtherMail, Basstok, XenForo }
private enum class AccountPage { Home, Profile, Phone, ChatApp, MessagesHistory, Privacy, About, Subscription }
private enum class AccessAction { RemoveDevice, DeleteAccount, DeleteMembership }

private val AccountAddition.title: String
    @Composable
    get() = when (this) {
        AccountAddition.Gmail -> "Google"
        AccountAddition.Outlook -> "Microsoft"
        AccountAddition.OtherMail -> stringResource(R.string.android_account_other_mail)
        AccountAddition.Basstok -> "Basstok"
        AccountAddition.XenForo -> "XenForo"
    }

private val AccountAddition.mailProvider: MailboxProvider?
    get() = when (this) {
        AccountAddition.Gmail -> MailboxProvider.google
        AccountAddition.Outlook -> MailboxProvider.microsoft
        else -> null
    }

private val AccountAddition.isMail: Boolean get() = mailProvider != null || this == AccountAddition.OtherMail

@Composable
private fun AccountMailMark(addition: AccountAddition) {
    val artwork = when (addition) {
        AccountAddition.Gmail -> R.drawable.account_google
        AccountAddition.Outlook -> R.drawable.account_microsoft
        else -> null
    }
    if (artwork != null) Image(painterResource(artwork), null, modifier = Modifier.size(26.dp))
    else Icon(painterResource(R.drawable.ms_mail), null, modifier = Modifier.size(26.dp))
}

@Composable
internal fun AccountRow(
    title: String, summary: String? = null, tag: String? = null,
    leading: (@Composable () -> Unit)? = null, action: () -> Unit,
) {
    ListItem(onClick = action,
        supportingContent = summary?.let { { Text(it) } },
        leadingContent = leading,
        modifier = if (tag == null) Modifier else Modifier.testTag(tag)) {
        Text(title)
    }
}


// Mail additions use the current owner's private Mailbox. The shell supplies
// navigation only for its Channel rows.
@Composable
internal fun NativeAccountPage(
    state: AppState, model: BasstokViewModel, isCommunity: Boolean?,
    openContacts: () -> Unit,
    openAdministration: () -> Unit,
    additions: Map<AccountAddition, () -> Unit>,
    mailReturn: DeepLinkRequest? = null,
    openEmail: () -> Unit = { model.navigate(Destination.Email) },
    advertisedCallerId: Boolean = false,
    close: (() -> Unit)? = null,
) {
    check(state.signedIn)
    val epoch by model.sessionEpoch.collectAsState()
    key(epoch) {
        AccountSettings(state, model, isCommunity, openContacts, openAdministration, additions, mailReturn, openEmail, close, advertisedCallerId)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AccountSettings(
    state: AppState, model: BasstokViewModel, isCommunity: Boolean?,
    openContacts: () -> Unit, openAdministration: () -> Unit,
    additions: Map<AccountAddition, () -> Unit>, mailReturn: DeepLinkRequest?, openEmail: () -> Unit,
    close: (() -> Unit)?, advertisedCallerId: Boolean,
) {
    val owner = model.communicationOwner()
    var callerId by remember(owner, advertisedCallerId) { mutableStateOf<SponsoredCallerId?>(null) }
    var callerChoice by remember(owner) { mutableStateOf(owner?.let(model::callerIdChoice) ?: CallerIdChoice.Basstok) }
    var showCallerId by remember(owner, advertisedCallerId) { mutableStateOf(false) }
    var callerRefresh by remember(owner, advertisedCallerId) { mutableIntStateOf(0) }
    LifecycleStartEffect(owner, advertisedCallerId) {
        if (advertisedCallerId) callerRefresh++
        onStopOrDispose { }
    }
    LaunchedEffect(owner, advertisedCallerId, callerRefresh) {
        if (owner != null && advertisedCallerId && callerRefresh > 0) {
            try { callerId = model.communication(owner) { sponsoredCallerId() } }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { callerId = null }
            if (callerId == null) showCallerId = false
        }
    }
    var page by remember { mutableStateOf(AccountPage.Home) }
    var mailAddition by rememberSaveable { mutableStateOf<AccountAddition?>(null) }
    var member by remember { mutableStateOf<Member?>(null) }
    var phone by remember { mutableStateOf<String?>(null) }
    var profileError by remember { mutableStateOf<String?>(null) }
    var reload by remember { mutableIntStateOf(0) }
    var confirmation by remember { mutableStateOf<AccessAction?>(null) }
    var deletionTarget by remember { mutableStateOf<Account?>(null) }
    var deletionName by remember { mutableStateOf("") }
    var submitting by remember { mutableStateOf(false) }
    var deletionError by remember { mutableStateOf<String?>(null) }
    var showAccounts by remember { mutableStateOf(false) }
    val custody = model.custodyScope()
    var showImported by remember(custody) { mutableStateOf(false) }
    var showSavedContributions by remember(custody) { mutableStateOf(false) }
    val uri = LocalUriHandler.current
    val scope = rememberCoroutineScope()
    val failed = stringResource(R.string.android_account_continue_error)
    val isManager = member?.systemLabels?.contains(SystemLabel.Manager) == true
    val personal = isCommunity == false
    // Calling can still be loading or unavailable. Messaging has its own Account capability.
    val chatAppOwner = owner.takeUnless { isCommunity == true }
    val chatAppFence = model.presentationAuthorityFence()
    val account = state.account?.takeIf { it.id == state.resolvedAccountId }
    LaunchedEffect(reload, personal) {
        profileError = null
        try {
            member = model.currentMemberProfile()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            profileError = failed
        }
        if (personal) {
            try {
                phone = model.accountPhone(AccountPhoneAction.Load).verifiedPhone?.phoneNumber
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // A transient read failure retains the last same-Account number.
            }
        }
    }
    fun back() {
        when (page) {
            AccountPage.Home -> close?.invoke()
            AccountPage.Phone, AccountPage.ChatApp, AccountPage.MessagesHistory -> page = AccountPage.Profile
            else -> page = AccountPage.Home
        }
    }
    val selectedMail = mailAddition
    if (selectedMail != null && personal && owner != null) {
        val fence = model.presentationAuthorityFence()
        key(owner, fence, selectedMail) {
            val setup = remember { AccountMailSetupSession(model, owner, fence) }
            AccountMailSetup(setup, selectedMail.mailProvider, selectedMail.title, mailReturn,
                close = { mailAddition = null },
                openEmail = { setup.requireCurrent(); mailAddition = null; openEmail() })
        }
        return
    }

    callerId?.takeIf { showCallerId && advertisedCallerId }?.let { identity ->
        if (owner != null) key(owner, identity.personalNumber) {
            SponsoredCallerIdSettings(model, owner, identity, callerChoice,
                update = { callerId = it }, choose = { choice ->
                    model.chooseCallerId(owner, choice)
                    callerChoice = choice
                    showCallerId = false
                }, close = { showCallerId = false })
        }
    }
    BackHandler(page != AccountPage.Home && !submitting, onBack = ::back)
    if (page == AccountPage.Subscription) {
        AccountPlanScreen(model, close = ::back)
        return
    }
    val title = when (page) {
        AccountPage.Home -> localized("Account")
        AccountPage.Profile -> stringResource(R.string.android_account_profile)
        AccountPage.Phone -> stringResource(R.string.android_account_change_phone)
        AccountPage.ChatApp -> stringResource(R.string.chat_app_connect)
        AccountPage.MessagesHistory -> stringResource(R.string.xmpp_history_title)
        AccountPage.Privacy -> localized("Privacy")
        AccountPage.About -> localized("About")
        AccountPage.Subscription -> stringResource(R.string.android_account_subscription)
    }
    val scroll = if (page == AccountPage.Home) TopAppBarDefaults.exitUntilCollapsedScrollBehavior() else null
    Column(Modifier.fillMaxSize().then(if (scroll != null) Modifier.nestedScroll(scroll.nestedScrollConnection) else Modifier)) {
        val titleContent: @Composable () -> Unit = {
            Text(title, modifier = Modifier.testTag("account-title"), maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        val navigation: @Composable () -> Unit = {
            if (page != AccountPage.Home) IconButton(onClick = ::back, enabled = !submitting) {
                Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
            }
        }
        val actions: @Composable RowScope.() -> Unit = {
            if (page == AccountPage.Home && close != null)
                TextButton(onClick = ::back, enabled = !submitting) { Text(localized("Done")) }
        }
        val insets = WindowInsets(0, 0, 0, 0)
        if (scroll != null) MediumFlexibleTopAppBar(title = titleContent, navigationIcon = navigation,
            actions = actions, windowInsets = insets, scrollBehavior = scroll)
        else TopAppBar(title = titleContent, navigationIcon = navigation, actions = actions, windowInsets = insets)
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).testTag("account-scroll")) {
            when (page) {
                AccountPage.Home -> {
                    AccountRow(stringResource(R.string.android_account_profile), member?.displayName, tag = "account-profile",
                        leading = {
                            val profile = member
                            if (profile != null) MemberAvatar(profile.displayName, profile.id, model, 48.dp)
                            else Icon(painterResource(R.drawable.ms_account_circle), null, Modifier.size(40.dp))
                        }) {
                        page = AccountPage.Profile
                    }
                    val availableAdditions = AccountAddition.entries.mapNotNull { addition ->
                        val open: (() -> Unit)? = when {
                            addition == AccountAddition.XenForo && BuildConfig.PUBLIC_FREE_RELEASE -> null
                            addition.isMail -> if (personal) ({ mailAddition = addition }) else null
                            addition in additions -> additions.getValue(addition)
                            addition == AccountAddition.Basstok && personal -> ({ showAccounts = true })
                            else -> null
                        }
                        open?.let { addition to it }
                    }
                    if (availableAdditions.isNotEmpty()) {
                        Text(stringResource(R.string.android_account_add_to_basstok), style = MaterialTheme.typography.titleLargeEmphasized,
                            modifier = Modifier.padding(start = 16.dp, top = 16.dp, bottom = 8.dp).semantics { heading() })
                        Column(Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
                            availableAdditions.forEachIndexed { index, (addition, open) ->
                                SegmentedListItem(onClick = open,
                                    shapes = ListItemDefaults.segmentedShapes(index, availableAdditions.size),
                                    modifier = Modifier.testTag("account-add-${addition.name.lowercase(java.util.Locale.ROOT)}"),
                                    leadingContent = {
                                        if (addition.isMail) AccountMailMark(addition)
                                        else Icon(painterResource(if (addition == AccountAddition.Basstok) R.drawable.ms_add else R.drawable.ms_forum), null)
                                    }) { Text(addition.title) }
                            }
                        }
                    }
                    Spacer(Modifier.height(16.dp))
                    if (personal) AccountRow(stringResource(R.string.android_account_subscription), tag = "open-plan",
                        leading = { Icon(painterResource(R.drawable.ms_check_circle), null) }) {
                        page = AccountPage.Subscription
                    }
                    if (personal) AccountRow(localized("Contacts"),
                        leading = { Icon(painterResource(R.drawable.ms_contact_page), null) },
                        action = openContacts)
                    if (personal && advertisedCallerId && callerId != null) {
                        AccountRow(localized("Calls"), localized("Calling from"), tag = "account-calls",
                            leading = { Icon(painterResource(R.drawable.ms_call), null) }) { showCallerId = true }
                    }
                    if (isCommunity == true && state.accountSafety?.canReadAdministration == true) {
                        AccountRow(localized("Administration"),
                            leading = { Icon(painterResource(R.drawable.ms_settings), null) },
                            action = openAdministration)
                    }
                    if (custody != null) {
                        AccountRow(localized("Imported conversations"), tag = "account-imported-conversations") { showImported = true }
                        if (personal) AccountRow(localized("Saved contributions"), tag = "account-saved-contributions") {
                            showSavedContributions = true
                        }
                    }
                    AccountRow(localized("Privacy"), leading = { Icon(painterResource(R.drawable.ms_shield), null) }) { page = AccountPage.Privacy }
                    AccountRow(localized("About"), leading = { Icon(painterResource(R.drawable.ms_info), null) }) { page = AccountPage.About }
                }
                AccountPage.Profile -> {
                    Column(Modifier.padding(horizontal = 16.dp)) {
                        AccountNameFields(model, onSaved = { member = it })
                        profileError?.let {
                            Text(it, color = MaterialTheme.colorScheme.error)
                            TextButton(onClick = { reload++ }) { Text(localized("Retry")) }
                        }
                    }
                    phone?.let { verified ->
                        ListItem(headlineContent = { Text(stringResource(R.string.android_account_verified_phone)) },
                            supportingContent = { Text(verified) })
                    }
                    if (personal) AccountRow(stringResource(R.string.android_account_change_phone)) {
                        page = AccountPage.Phone
                    }
                    if (chatAppOwner != null) key(chatAppOwner, chatAppFence) {
                        AccountChatAppEntry(model, chatAppOwner,
                            open = { page = AccountPage.ChatApp }, history = { page = AccountPage.MessagesHistory })
                    }
                    AccountRow(localized("Accounts"), tag = "switch-basstok") { showAccounts = true }
                    HorizontalDivider(Modifier.padding(vertical = 8.dp))
                    if (member != null && (!isManager || personal && account != null)) {
                        val full = isManager && personal
                        val label = when {
                            full -> stringResource(R.string.android_account_delete)
                            isCommunity == true -> stringResource(R.string.android_account_leave)
                            else -> localized("Request account deletion")
                        }
                        TextButton(
                            onClick = {
                                deletionName = ""
                                deletionError = null
                                deletionTarget = account.takeIf { full }
                                confirmation = if (full) AccessAction.DeleteAccount else AccessAction.DeleteMembership
                            },
                            modifier = Modifier.padding(horizontal = 16.dp).testTag("delete-account"),
                        ) { Text(label, color = MaterialTheme.colorScheme.error) }
                    }
                    TextButton(onClick = { confirmation = AccessAction.RemoveDevice },
                        modifier = Modifier.padding(horizontal = 16.dp).testTag("disconnect-community")) {
                        Text(stringResource(R.string.android_account_remove_device))
                    }
                    state.error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(horizontal = 16.dp)) }
                }
                AccountPage.Phone -> {
                    Column(Modifier.padding(horizontal = 16.dp)) {
                        AccountPhoneFields(perform = { action ->
                            model.accountPhone(action).also { phone = it.verifiedPhone?.phoneNumber }
                        }, replacing = true)
                    }
                }
                AccountPage.ChatApp -> if (chatAppOwner != null) key(chatAppOwner, chatAppFence) {
                    AccountChatAppSettings(model, chatAppOwner, close = ::back)
                }
                AccountPage.MessagesHistory -> if (chatAppOwner != null) key(chatAppOwner, chatAppFence) {
                    AccountMessagesHistory(model, chatAppOwner)
                }
                AccountPage.Privacy -> {
                    AccountRow(localized("Privacy policy")) { uri.openUri(BuildConfig.PRIVACY_URL) }
                    AccountRow(localized("About account deletion")) { uri.openUri(BuildConfig.ACCOUNT_DELETION_URL) }
                }
                AccountPage.About -> {
                    ListItem(headlineContent = { Text("Basstok") },
                        supportingContent = { Text("${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})") })
                    AccountRow(localized("Terms of use")) { uri.openUri(BuildConfig.TERMS_URL) }
                    if (state.accountSafety?.termsAccepted == false) {
                        TextButton(onClick = { model.acceptTerms() }, enabled = !state.busy,
                            modifier = Modifier.padding(horizontal = 16.dp)) { Text(localized("Accept current Terms of Use")) }
                    }
                    AccountRow(localized("Support")) { uri.openUri(BuildConfig.SUPPORT_URL) }
                }
                AccountPage.Subscription -> Unit
            }
        }
    }
    if (showAccounts) {
        AlertDialog(onDismissRequest = { showAccounts = false },
            title = { Text(localized("Accounts")) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    BasstokAddressFields(state, model, opened = { showAccounts = false })
                }
            },
            confirmButton = { TextButton(onClick = { showAccounts = false }) { Text(localized("Done")) } })
    }
    if (showImported && custody != null) ImportedConversationsSheet(model, custody) { showImported = false }
    if (showSavedContributions && custody != null)
        SavedContributionsSheet(model, custody) { showSavedContributions = false }
    val action = confirmation ?: return
    val destructiveLabel = when (action) {
        AccessAction.RemoveDevice -> stringResource(R.string.android_account_remove_device)
        AccessAction.DeleteAccount -> stringResource(R.string.android_account_delete)
        AccessAction.DeleteMembership -> if (isCommunity == true) stringResource(R.string.android_account_leave)
            else localized("Request account deletion")
    }
    val disclosure = when (action) {
        AccessAction.RemoveDevice -> stringResource(R.string.android_account_remove_explanation)
        AccessAction.DeleteAccount -> stringResource(R.string.android_account_delete_explanation, deletionTarget?.name.orEmpty())
        AccessAction.DeleteMembership -> stringResource(R.string.android_account_membership_delete_explanation)
    }
    AlertDialog(
        onDismissRequest = { if (!submitting) confirmation = null },
        title = { Text(destructiveLabel) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(disclosure)
                if (action == AccessAction.DeleteAccount) {
                    OutlinedTextField(deletionName, { deletionName = it.take(deletionTarget?.name?.length ?: 0) }, label = { Text(localized("Account name")) },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        enabled = !submitting, singleLine = true, modifier = Modifier.testTag("delete-account-name"))
                }
                deletionError?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        },
        confirmButton = {
            val confirmedName = action != AccessAction.DeleteAccount ||
                deletionTarget?.id == account?.id && deletionName == deletionTarget?.name && deletionName == account?.name
            TextButton(enabled = !submitting && !state.busy && confirmedName,
                modifier = Modifier.testTag("delete-account-confirm"),
                onClick = {
                    if (submitting) return@TextButton
                    submitting = true
                    deletionError = null
                    scope.launch {
                        try {
                            when (action) {
                                AccessAction.RemoveDevice -> model.signOut().join()
                                AccessAction.DeleteAccount -> model.deletePersonalAccount(checkNotNull(deletionTarget), deletionName)
                                AccessAction.DeleteMembership -> model.deleteCurrentMembership()
                            }
                            confirmation = null
                        } catch (cancelled: CancellationException) {
                            throw cancelled
                        } catch (failure: Exception) {
                            deletionError = (failure as? com.basstok.app.api.ApiFailure)?.message ?: failed
                        } finally { submitting = false }
                    }
                }) { Text(destructiveLabel, color = MaterialTheme.colorScheme.error) }
        },
        dismissButton = {
            TextButton(onClick = { confirmation = null }, enabled = !submitting) { Text(localized("Cancel")) }
        },
    )
}
