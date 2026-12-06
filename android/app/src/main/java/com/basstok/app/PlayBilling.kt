package com.basstok.app



import android.app.Activity
import android.content.Context
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import com.android.billingclient.api.*
import com.basstok.app.model.validGooglePurchaseToken
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal enum class PlayStoreEvent { Changed, Cancelled, Unavailable }
internal enum class PlayPurchaseState { Pending, Purchased }
internal enum class PlayLaunchResult { Started, Cancelled, AlreadyOwned }
internal class PlayMonthlyOffer(val productId: String, val basePlanId: String, val price: String)
internal class PlayPurchase(val productIds: List<String>, val accountBinding: String?, val token: String,
    val state: PlayPurchaseState, val suspended: Boolean = false) {
    init {
        require(productIds.size in 1..8 && productIds.all { it.isNotEmpty() && it.length <= 255 })
        require(validGooglePurchaseToken(token) || state == PlayPurchaseState.Pending && token.isEmpty())
        require(accountBinding == null || accountBinding.length in 1..64)
    }
}

internal interface PlanStore {
    val updates: SharedFlow<PlayStoreEvent>
    suspend fun offer(productId: String, basePlanId: String): PlayMonthlyOffer?
    suspend fun purchases(): List<PlayPurchase>
    fun launch(offer: PlayMonthlyOffer, accountBinding: String): PlayLaunchResult
    fun close()
}

internal class PlayBilling(context: Context, private val activity: () -> Activity?) : PlanStore {
    private val events = MutableSharedFlow<PlayStoreEvent>(extraBufferCapacity = 1, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    override val updates: SharedFlow<PlayStoreEvent> = events
    private val connection = Mutex()
    @Volatile private var closed = false
    private var selected: Pair<PlayMonthlyOffer, BillingFlowParams.ProductDetailsParams>? = null
    private val client = BillingClient.newBuilder(context.applicationContext)
        .setListener { result, _ ->
            if (!closed) events.tryEmit(when (result.responseCode) {
                BillingClient.BillingResponseCode.OK, BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED -> PlayStoreEvent.Changed
                BillingClient.BillingResponseCode.USER_CANCELED -> PlayStoreEvent.Cancelled
                else -> PlayStoreEvent.Unavailable
            })
        }
        .enablePendingPurchases(PendingPurchasesParams.newBuilder().enableOneTimeProducts().build())
        .enableAutoServiceReconnection()
        .build()

    private suspend fun connect() = connection.withLock {
        check(!closed)
        if (!client.isReady) withTimeout(15_000) {
            suspendCancellableCoroutine<Unit> { continuation ->
                client.startConnection(object : BillingClientStateListener {
                    override fun onBillingSetupFinished(result: BillingResult) {
                        if (!continuation.isActive) return
                        if (!closed && result.responseCode == BillingClient.BillingResponseCode.OK) continuation.resume(Unit)
                        else continuation.resumeWithException(IllegalStateException("Google Play billing is unavailable"))
                    }
                    override fun onBillingServiceDisconnected() {
                        if (continuation.isActive) continuation.resumeWithException(IllegalStateException("Google Play billing disconnected"))
                    }
                })
            }
        }
        check(!closed && client.isReady)
    }

    override suspend fun offer(productId: String, basePlanId: String): PlayMonthlyOffer? {
        selected = null
        connect()
        if (client.isFeatureSupported(BillingClient.FeatureType.SUBSCRIPTIONS).responseCode != BillingClient.BillingResponseCode.OK) return null
        val query = QueryProductDetailsParams.newBuilder().setProductList(listOf(
            QueryProductDetailsParams.Product.newBuilder().setProductId(productId).setProductType(BillingClient.ProductType.SUBS).build()
        )).build()
        val result = withTimeout(15_000) { client.queryProductDetails(query) }
        check(!closed && result.billingResult.responseCode == BillingClient.BillingResponseCode.OK)
        val product = result.productDetailsList?.singleOrNull()?.takeIf {
            it.productId == productId && it.productType == BillingClient.ProductType.SUBS
        } ?: return null
        val offers = product.subscriptionOfferDetails.orEmpty()
        check(offers.size <= 50)
        val offer = offers.singleOrNull {
            it.basePlanId == basePlanId && it.offerId == null && it.installmentPlanDetails == null
        } ?: return null
        val phase = offer.pricingPhases.pricingPhaseList.singleOrNull()?.takeIf {
            it.billingPeriod == "P1M" && it.recurrenceMode == ProductDetails.RecurrenceMode.INFINITE_RECURRING &&
                it.priceAmountMicros > 0 && it.formattedPrice.isNotBlank()
        } ?: return null
        val presentation = PlayMonthlyOffer(productId, basePlanId, phase.formattedPrice)
        selected = presentation to BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(product)
            .setOfferToken(offer.offerToken).build()
        return presentation
    }

    override suspend fun purchases(): List<PlayPurchase> {
        connect()
        val result = withTimeout(15_000) {
            client.queryPurchasesAsync(QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.SUBS)
                .includeSuspendedSubscriptions(true).build())
        }
        check(!closed && result.billingResult.responseCode == BillingClient.BillingResponseCode.OK)
        check(result.purchasesList.size <= 64)
        return result.purchasesList.map { purchase ->
            check(purchase.packageName == BuildConfig.APPLICATION_ID && purchase.quantity == 1)
            PlayPurchase(purchase.products, purchase.accountIdentifiers?.obfuscatedAccountId, purchase.purchaseToken,
                when (purchase.purchaseState) {
                    Purchase.PurchaseState.PENDING -> PlayPurchaseState.Pending
                    Purchase.PurchaseState.PURCHASED -> PlayPurchaseState.Purchased
                    else -> error("Unconfirmed Google Play purchase")
                }, purchase.isSuspended)
        }
    }

    override fun launch(offer: PlayMonthlyOffer, accountBinding: String): PlayLaunchResult {
        check(!closed && client.isReady)
        require(accountBinding.length in 1..64 && accountBinding.none { it.isISOControl() })
        val selection = requireNotNull(selected).takeIf { it.first === offer } ?: error("Refresh the plan before purchasing")
        val host = requireNotNull(activity())
        check(!host.isFinishing && !host.isDestroyed)
        check(host is LifecycleOwner && host.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
        val parameters = BillingFlowParams.newBuilder().setProductDetailsParamsList(listOf(selection.second))
            .setObfuscatedAccountId(accountBinding).build()
        return when (client.launchBillingFlow(host, parameters).responseCode) {
            BillingClient.BillingResponseCode.OK -> PlayLaunchResult.Started
            BillingClient.BillingResponseCode.USER_CANCELED -> PlayLaunchResult.Cancelled
            BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED -> PlayLaunchResult.AlreadyOwned
            else -> error("Google Play purchase could not start")
        }
    }

    override fun close() {
        closed = true
        selected = null
        client.endConnection()
    }
}
