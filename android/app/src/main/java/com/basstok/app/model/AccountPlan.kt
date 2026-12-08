package com.basstok.app.model



import java.util.UUID
import org.json.JSONObject

internal enum class SubscriptionStore { apple, google_play }
internal enum class SubscriptionTier { monthly, enterprise }
internal data class GooglePlayProduct(val packageName: String, val productId: String, val basePlanId: String)

internal data class AccountPlan(
    val paid: Boolean,
    val testPurchase: Boolean,
    val accountBinding: String?,
    val paidUntilMillis: Long?,
    val checkedAtMillis: Long?,
    val autoRenews: Boolean,
    val store: SubscriptionStore?,
    val googlePlay: GooglePlayProduct?,
    val acknowledgementPending: Boolean,
    val tier: SubscriptionTier? = null,
) {
    fun isPaid(now: Long) = paid && paidUntilMillis != null && paidUntilMillis > now
    fun includesPaidPersonalNumber(now: Long) = isPaid(now) && !testPurchase && tier != SubscriptionTier.enterprise
}

internal sealed interface AccountPlanAction {
    data object Load : AccountPlanAction
    data object Refresh : AccountPlanAction
    class Verify(val purchaseToken: String) : AccountPlanAction {
        init { require(validGooglePurchaseToken(purchaseToken)) }
    }
}

internal fun validGooglePurchaseToken(value: String) = value.length in 1..4096 && value.all { it.code in 33..126 }

internal fun accountPlan(value: JSONObject): AccountPlan {
    val canPurchase = value.requiredBoolean("can_purchase")
    val binding = value.optionalStrictString("app_account_token")?.also {
        require(UUID.fromString(it).toString() == it)
    }
    val appleProduct = value.optionalStrictString("product_id")?.also {
        require(it.isNotEmpty() && it.toByteArray(Charsets.UTF_8).size <= 255)
    }
    require(!canPurchase || binding != null && appleProduct != null)
    fun timestamp(name: String): Long? = if (!value.has(name) || value.isNull(name)) null
        else value.requiredLong(name, 1, 253402300799000)
    val paid = value.requiredBoolean("paid")
    val testPurchase = value.requiredBoolean("test_purchase")
    val autoRenews = value.requiredBoolean("auto_renews")
    val until = timestamp("paid_until_ms")
    val checked = timestamp("checked_at_ms")
    require(paid == (until != null) && (until == null || checked != null && until > checked))
    val store = value.optionalStrictString("store")?.let(SubscriptionStore::valueOf)
    val google = value.optionalObject("google_play")?.let { product ->
        fun identifier(name: String): String = product.strictString(name).also {
            require(it.length in 1..253 && it.all { character -> character.code in 33..126 })
        }
        GooglePlayProduct(identifier("package_name"), identifier("product_id"), identifier("base_plan_id"))
    }
    require(google == null || binding != null && store != SubscriptionStore.apple)
    val acknowledgementPending = value.requiredBoolean("acknowledgement_pending")
    val awaitingPublication = store == SubscriptionStore.google_play && acknowledgementPending && checked == null &&
        !canPurchase && !paid && !testPurchase && !autoRenews
    require((store != null) == (checked != null) || awaitingPublication)
    require(store == null || binding != null)
    require(store != null || !paid && !testPurchase && !autoRenews)
    require(!acknowledgementPending || store == SubscriptionStore.google_play)
    val tier = value.optionalStrictString("tier")?.let(SubscriptionTier::valueOf)
    require(tier != SubscriptionTier.enterprise || store == SubscriptionStore.apple)
    return AccountPlan(paid, testPurchase, binding, until, checked,
        autoRenews, store, google, acknowledgementPending, tier)
}
