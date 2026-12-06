package com.basstok.app



import com.basstok.app.api.ApiFailure
import com.basstok.app.model.AccountPlan
import com.basstok.app.model.AccountPlanAction
import com.basstok.app.model.SubscriptionStore
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

internal enum class PlanNotice { Pending, Cancelled, Confirming, Restored, NotFound, OtherAccount, Suspended }
internal data class AccountPlanState(
    val plan: AccountPlan? = null,
    val offer: PlayMonthlyOffer? = null,
    val busy: Boolean = false,
    val awaitingStore: Boolean = false,
    val pending: Boolean = false,
    val notice: PlanNotice? = null,
    val error: String? = null,
    val denied: Boolean = false,
) {
    fun canBuy(now: Long) = !busy && !awaitingStore && !pending && offer != null &&
        plan?.accountBinding != null && !plan.acknowledgementPending && !plan.isPaid(now)
}

internal class AccountPlanController(
    private val scope: CoroutineScope,
    private val store: PlanStore,
    private val current: () -> Boolean,
    private val perform: suspend (AccountPlanAction) -> AccountPlan,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val mutableState = MutableStateFlow(AccountPlanState())
    val state: StateFlow<AccountPlanState> = mutableState
    private var job: Job? = null
    private var closed = false
    private var refreshAfter = false
    private val updates = scope.launch {
        store.updates.collect { event ->
            if (!closed && current()) when (event) {
                PlayStoreEvent.Changed -> if (job?.isActive == true) refreshAfter = true else refresh()
                PlayStoreEvent.Cancelled -> mutableState.value = state.value.copy(awaitingStore = false, notice = PlanNotice.Cancelled)
                PlayStoreEvent.Unavailable -> mutableState.value = state.value.copy(offer = null, awaitingStore = false,
                    error = localized("Google Play billing is unavailable. Try again later."))
            }
        }
    }

    private fun checkCurrent() {
        if (closed || !current()) throw CancellationException()
    }

    private fun run(operation: suspend () -> Unit) {
        if (closed || !current() || job?.isActive == true) return
        mutableState.value = state.value.copy(busy = true, error = null, denied = false)
        val operationJob = scope.launch(start = CoroutineStart.LAZY) {
            try {
                operation()
                checkCurrent()
            } catch (failure: Exception) {
                if (failure is CancellationException && failure !is TimeoutCancellationException) throw failure
                if (!closed && current()) {
                    val denied = failure is ApiFailure && failure.code == "plan_denied"
                    mutableState.value = (if (denied) AccountPlanState() else state.value).copy(offer = null,
                        awaitingStore = false, denied = denied, error = (failure as? ApiFailure)?.message
                            ?: localized("The plan could not be checked. Refresh before trying again; don’t buy again."))
                }
            } finally {
                job = null
                if (!closed && current()) {
                    mutableState.value = state.value.copy(busy = false)
                    if (refreshAfter) { refreshAfter = false; refresh() }
                } else mutableState.value = AccountPlanState()
            }
        }
        job = operationJob
        operationJob.start()
    }

    private suspend fun read(action: AccountPlanAction, binding: String? = state.value.plan?.accountBinding): AccountPlan {
        checkCurrent()
        val plan = perform(action)
        checkCurrent()
        check(binding == null || plan.accountBinding == binding)
        mutableState.value = state.value.copy(plan = plan)
        return plan
    }

    private suspend fun reconcile(plan: AccountPlan, explicit: Boolean): Boolean {
        val product = plan.googlePlay ?: return false
        check(product.packageName == BuildConfig.APPLICATION_ID)
        val purchases = store.purchases()
        checkCurrent()
        check(purchases.size <= 64)
        val matchingProduct = purchases.filter { it.productIds == listOf(product.productId) }
        val matching = matchingProduct.filter { it.accountBinding == plan.accountBinding }
        val purchased = matching.filter { it.state == PlayPurchaseState.Purchased }.distinctBy { it.token }
        check(purchased.size <= 1)
        val pending = matching.any { it.state == PlayPurchaseState.Pending }
        val otherAccount = matchingProduct.any { it.accountBinding != plan.accountBinding }
        val notice = when {
            pending -> PlanNotice.Pending
            matching.any { it.suspended } -> PlanNotice.Suspended
            purchased.isNotEmpty() -> if (explicit) PlanNotice.Restored else null
            otherAccount && explicit -> PlanNotice.OtherAccount
            explicit -> PlanNotice.NotFound
            else -> null
        }
        mutableState.value = state.value.copy(pending = pending, awaitingStore = false, notice = notice)
        for (purchase in purchased) read(AccountPlanAction.Verify(purchase.token), plan.accountBinding)
        return matching.isNotEmpty() || otherAccount && explicit
    }

    private suspend fun offer(plan: AccountPlan) {
        val product = plan.googlePlay
        val offer = if (product != null && product.packageName == BuildConfig.APPLICATION_ID &&
            plan.accountBinding != null && !plan.acknowledgementPending && !plan.isPaid(now())) store.offer(product.productId, product.basePlanId) else null
        checkCurrent()
        mutableState.value = state.value.copy(offer = offer)
    }

    fun refresh() = run {
        mutableState.value = state.value.copy(offer = null)
        var plan = read(AccountPlanAction.Load)
        if (plan.store == SubscriptionStore.google_play) plan = read(AccountPlanAction.Refresh)
        reconcile(plan, explicit = false)
        offer(requireNotNull(state.value.plan))
    }

    fun restore() = run {
        mutableState.value = state.value.copy(offer = null, notice = null)
        var plan = read(AccountPlanAction.Load)
        if (plan.store == SubscriptionStore.google_play) plan = read(AccountPlanAction.Refresh)
        if (plan.googlePlay == null) {
            mutableState.value = state.value.copy(notice = PlanNotice.NotFound)
        } else {
            reconcile(plan, explicit = true)
            if (state.value.plan?.store == SubscriptionStore.google_play && state.value.notice == PlanNotice.NotFound)
                mutableState.value = state.value.copy(notice = if (state.value.plan?.acknowledgementPending == true)
                    null else PlanNotice.Restored)
        }
        offer(requireNotNull(state.value.plan))
    }

    fun purchase() {
        if (!state.value.canBuy(now())) return
        run {
            mutableState.value = state.value.copy(offer = null, notice = null)
            val plan = read(AccountPlanAction.Load)
            if (plan.isPaid(now()) || plan.acknowledgementPending || reconcile(plan, explicit = true)) return@run
            offer(plan)
            checkCurrent()
            val offer = requireNotNull(state.value.offer)
            mutableState.value = state.value.copy(awaitingStore = true, notice = PlanNotice.Confirming)
            when (store.launch(offer, requireNotNull(plan.accountBinding))) {
                PlayLaunchResult.Started -> Unit
                PlayLaunchResult.Cancelled -> mutableState.value = state.value.copy(awaitingStore = false, notice = PlanNotice.Cancelled)
                PlayLaunchResult.AlreadyOwned -> {
                    mutableState.value = state.value.copy(offer = null)
                    reconcile(plan, explicit = true)
                }
            }
        }
    }

    fun close() {
        closed = true
        refreshAfter = false
        job?.cancel()
        updates.cancel()
        store.close()
        mutableState.value = AccountPlanState()
    }
}
