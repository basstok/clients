package com.basstok.app


import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.basstok.app.api.ApiFailure
import com.basstok.app.model.*
import java.text.NumberFormat
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

@Composable
internal fun PlanPhoneTerms(showReleaseTerms: Boolean = true) {
    Text(localized("Keep one personal US number where people can reach you while you subscribe."),
        modifier = Modifier.testTag("plan-phone-benefits"))
    Text(localized("Answered incoming and outgoing telephone calls use the same credit balance. Missed calls use no credit. With no credit, paid calls cannot connect."),
        style = MaterialTheme.typography.bodySmall)
    val numbers = NumberFormat.getIntegerInstance(AppLocalization.presentationLocale)
    val minutes = numbers.format(BuildConfig.MONTHLY_VOICE_MINUTES)
    val terms = if (BuildConfig.CALL_MINIMUM_SECONDS == 60 && BuildConfig.CALL_INCREMENT_SECONDS == 60) {
        localized("Each monthly renewal includes {0} shared minutes. Each answered call uses at least one minute, and partial minutes round up.", minutes)
    } else {
        localized("Each monthly renewal includes {0} shared minutes. Answered calls are billed for at least {1} seconds, rounded up in {2}-second increments.",
            minutes, numbers.format(BuildConfig.CALL_MINIMUM_SECONDS), numbers.format(BuildConfig.CALL_INCREMENT_SECONDS))
    }
    Text(terms, style = MaterialTheme.typography.bodySmall, modifier = Modifier.testTag("plan-phone-minutes"))
    if (showReleaseTerms) NumberReleaseTerms()
}

@Composable
private fun NumberReleaseTerms() {
    Text(localized("Your number stays yours through the paid period and any renewal grace period. After that, it is released and may be assigned to someone else."),
        style = MaterialTheme.typography.bodySmall)
}

@Composable
internal fun AccountPlanNumber(plan: AccountPlan, perform: suspend (AccountPhoneNumberAction) -> AccountPhoneNumber) {
    val scope = rememberCoroutineScope()
    var status by remember { mutableStateOf<AccountPhoneNumber?>(null) }
    var busy by remember { mutableStateOf(true) }
    var failure by remember { mutableStateOf(false) }
    var denied by remember { mutableStateOf(false) }
    var hadNumberHistory by remember { mutableStateOf(false) }
    fun paid() = plan.includesPaidPersonalNumber(System.currentTimeMillis())
    suspend fun run(action: AccountPhoneNumberAction) {
        failure = false
        denied = false
        try {
            val value = perform(action)
            status = value
            hadNumberHistory = value.hasNumberHistory
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) {
            status = null
            denied = error is ApiFailure && error.status in setOf(401, 403)
            failure = true
        } finally { busy = false }
    }
    fun submit(action: AccountPhoneNumberAction) {
        if (busy || action != AccountPhoneNumberAction.Load && status?.setupAction(paid()) != action) return
        busy = true
        scope.launch { run(action) }
    }
    // Opening or returning from Play only reads the admitted creator’s number.
    LaunchedEffect(Unit) { run(AccountPhoneNumberAction.Load) }
    if (denied || !paid() && !hadNumberHistory) return
    val current = status
    HorizontalDivider()
    Column(Modifier.fillMaxWidth().testTag("plan-personal-number"), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(localized("My Number"), style = MaterialTheme.typography.titleLarge)
        if (paid()) PlanPhoneTerms(showReleaseTerms = current?.showsReleaseTerms == true)
        else if (current?.releaseOnExpiry == true) NumberReleaseTerms()
        if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
        if (current != null) {
            current.number?.let {
                Text(it, style = MaterialTheme.typography.titleMedium, modifier = Modifier.testTag("assigned-phone-number"))
            }
            val explanation = when (current.state) {
                NumberAssignment.not_assigned -> if (current.canEnsure) null
                    else localized("Number setup isn’t available for this account yet. Your existing services are unchanged.")
                NumberAssignment.pending -> localized("Your number is being set up. Check setup to confirm its status.")
                NumberAssignment.assigned -> localized("Your Basstok number. Check each service’s availability below.")
                NumberAssignment.suspended -> localized("Your number is paused. Check your plan to restore eligible services.")
                NumberAssignment.release_pending -> localized("Your number is being released. New calls and texts are stopped.")
                NumberAssignment.released -> localized("This number has been released and is no longer yours.")
            }
            explanation?.let { Text(it) }
            if (current.number != null) {
                for ((name, readiness) in listOf(
                    "Receive calls" to current.calls, "Make calls" to current.outgoingCalls,
                    "Receive texts" to current.receivingTexts, "Send texts" to current.sendingTexts,
                    "Receive faxes" to current.receivingFaxes,
                )) {
                    ListItem(headlineContent = { Text(localized(name)) },
                        supportingContent = { Text(localized(readiness.title)) })
                }
            }
            current.setupAction(paid())?.let { action ->
                Button(onClick = { submit(action) }, enabled = !busy,
                    modifier = Modifier.testTag("phone-number-ensure")) {
                    Text(localized(if (action is AccountPhoneNumberAction.SetUp) "Set up my number" else "Check setup"))
                }
            }
        }
        if (failure) Text(localized("Couldn’t check"), color = MaterialTheme.colorScheme.error)
        if (!busy && (failure || current?.setupAction(paid()) == null)) {
            TextButton(onClick = { submit(AccountPhoneNumberAction.Load) }, modifier = Modifier.testTag("phone-number-refresh")) {
                Text(localized("Refresh status"))
            }
        }
    }
}
