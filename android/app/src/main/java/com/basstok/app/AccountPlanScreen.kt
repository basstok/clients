package com.basstok.app



import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.basstok.app.model.AccountPhoneNumber
import com.basstok.app.model.AccountPhoneNumberAction
import com.basstok.app.model.SubscriptionStore
import com.basstok.app.model.SubscriptionTier
import java.text.DateFormat
import java.text.SimpleDateFormat
import java.util.Date
import kotlinx.coroutines.CancellationException

@Composable
internal fun AccountPlanScreen(model: BasstokViewModel, close: () -> Unit) {
    val epoch = remember { model.sessionEpoch.value }
    val currentEpoch by model.sessionEpoch.collectAsState()
    val currentState by model.state.collectAsState()
    val context = LocalContext.current
    val activity by rememberUpdatedState(LocalActivity.current)
    val scope = rememberCoroutineScope()
    val controller = remember {
        AccountPlanController(scope, PlayBilling(context) { activity }, current = {
            model.sessionEpoch.value == epoch && (model.state.value.signedIn || model.state.value.phoneVerificationRequired)
        }, perform = model::accountPlan)
    }
    DisposableEffect(controller) { onDispose { controller.close() } }
    val current = epoch == currentEpoch && (currentState.signedIn || currentState.phoneVerificationRequired)
    LaunchedEffect(current) { if (!current) close() }
    if (!current) return
    val authority = model.presentationAuthorityFence()
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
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
        Surface(Modifier.fillMaxSize()) {
            val owner = model.communicationOwner()
            key(owner, authority) {
                AccountPlanContent(controller, numberAction = owner?.let { admitted ->
                    { action ->
                        if (model.sessionEpoch.value != epoch || model.presentationAuthorityFence() != authority)
                            throw CancellationException()
                        model.communication(admitted) { accountPhoneNumber(action) }
                    }
                }, close = close)
            }
        }
    }
}

@Composable
internal fun AccountPlanContent(
    controller: AccountPlanController,
    numberAction: (suspend (AccountPhoneNumberAction) -> AccountPhoneNumber)? = null,
    close: () -> Unit,
) {
    val state by controller.state.collectAsState()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val uri = LocalUriHandler.current
    BackHandler(onBack = close)
    DisposableEffect(controller, lifecycle) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_RESUME) controller.refresh() }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val locale = AppLocalization.presentationLocale
    val uses24HourClock = android.text.format.DateFormat.is24HourFormat(LocalContext.current)
    Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.TopCenter) {
        Column(Modifier.widthIn(max = 600.dp).fillMaxWidth().verticalScroll(rememberScrollState())
            .padding(24.dp).testTag("account-plan"), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            TextButton(onClick = close) { Text(localized("Back")) }
            Text(localized("Plan"), style = MaterialTheme.typography.headlineLarge)
            val plan = state.plan
            if (plan != null) {
                Text(localized(if (plan.isPaid(System.currentTimeMillis())) "Paid plan" else "Free plan"),
                    style = MaterialTheme.typography.titleLarge, modifier = Modifier.testTag("plan-status"))
                if (plan.isPaid(System.currentTimeMillis())) {
                    Text(localized("Paid until") + " · " + DateFormat.getDateInstance(DateFormat.DEFAULT, locale).format(Date(requireNotNull(plan.paidUntilMillis))))
                    if (!plan.autoRenews) Text(localized("This subscription will not renew."))
                }
                if (plan.testPurchase) Text(localized("Test purchase"), modifier = Modifier.testTag("plan-test-purchase"))
                plan.checkedAtMillis?.let {
                    val skeleton = if (uses24HourClock) "yMMMdHm" else "yMMMdhm"
                    val pattern = android.text.format.DateFormat.getBestDateTimePattern(locale, skeleton)
                    Text(localized("Last checked") + " · " + SimpleDateFormat(pattern, locale).format(Date(it)),
                        style = MaterialTheme.typography.bodySmall)
                }
                if (plan.acknowledgementPending) Text(localized("Google Play is still confirming this purchase. Refresh to check its status."),
                    modifier = Modifier.testTag("plan-acknowledgement-pending"))
                if (!plan.isPaid(System.currentTimeMillis()) && plan.tier != SubscriptionTier.enterprise) PlanPhoneTerms()
                if (plan.store == SubscriptionStore.apple) {
                    Text(localized("This subscription is managed through the App Store."), modifier = Modifier.testTag("plan-apple"))
                } else if (state.offer != null) {
                    Button(onClick = controller::purchase, enabled = state.canBuy(System.currentTimeMillis()),
                        modifier = Modifier.testTag("plan-subscribe")) {
                        Text(localized("Subscribe · {0} per month", state.offer!!.price))
                    }
                    Text(localized("Renews monthly through Google Play until cancelled. Manage or cancel in Google Play."),
                        style = MaterialTheme.typography.bodySmall)
                } else if (!state.busy && !plan.isPaid(System.currentTimeMillis()) && !state.pending &&
                    !plan.acknowledgementPending && state.error == null) {
                    Text(localized("Plans aren’t available yet."), modifier = Modifier.testTag("plan-unavailable"))
                }
            }
            if (state.busy) CircularProgressIndicator(Modifier.testTag("plan-loading"))
            state.notice?.let { notice ->
                Text(localized(when (notice) {
                    PlanNotice.Pending -> "Your purchase is pending in Google Play. Your plan changes only after payment is confirmed."
                    PlanNotice.Cancelled -> "Purchase cancelled."
                    PlanNotice.Confirming -> "Complete your purchase in Google Play."
                    PlanNotice.Restored -> "Purchase checked."
                    PlanNotice.NotFound -> "No purchase was found for this Account."
                    PlanNotice.OtherAccount -> "This Google Play subscription belongs to another Account. Recover that Account to use it."
                    PlanNotice.Suspended -> "This subscription is paused or needs attention in Google Play."
                }), modifier = Modifier.testTag("plan-notice"))
            }
            state.error?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.testTag("plan-error")) }
            Text(localized("Your subscription applies to this Account. It does not verify your access or activate Admin. Calling and other services keep their own setup."))
            Text(stringResource(R.string.comm_phone_plan_summary))
            if (plan != null && numberAction != null) {
                key(plan.accountBinding, plan.tier, plan.paid, plan.testPurchase, plan.paidUntilMillis) {
                    AccountPlanNumber(plan, state.busy, numberAction)
                }
            }
            HorizontalDivider()
            TextButton(onClick = controller::refresh, enabled = !state.busy, modifier = Modifier.testTag("plan-refresh")) { Text(localized("Refresh")) }
            if (plan?.googlePlay != null) {
                TextButton(onClick = controller::restore, enabled = !state.busy, modifier = Modifier.testTag("plan-restore")) { Text(localized("Restore purchases")) }
            }
            if (plan?.store == SubscriptionStore.google_play || plan?.googlePlay != null) {
                TextButton(onClick = { uri.openUri("https://play.google.com/store/account/subscriptions") }, enabled = !state.busy,
                    modifier = Modifier.testTag("plan-manage")) { Text(localized("Manage subscription")) }
            }
            TextButton(onClick = { uri.openUri(BuildConfig.TERMS_URL) }) { Text(localized("Terms of use")) }
            TextButton(onClick = { uri.openUri(BuildConfig.PRIVACY_URL) }) { Text(localized("Privacy policy")) }
        }
    }
}
