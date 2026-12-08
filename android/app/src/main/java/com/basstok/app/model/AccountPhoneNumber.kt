package com.basstok.app.model


import org.json.JSONObject

internal sealed interface AccountPhoneNumberAction {
    data object Load : AccountPhoneNumberAction
    data class SetUp(val token: String?) : AccountPhoneNumberAction
    data object CheckSetup : AccountPhoneNumberAction
}
internal enum class NumberAssignment { not_assigned, pending, assigned, suspended, release_pending, released }
internal enum class NumberReadiness(val title: String) {
    not_connected("Not ready"), ready("Ready"), connecting("Connecting"), setup_required("Not ready"),
    provider_setup("Not ready"), paid_plan_required("Paid plan required"), limit_reached("Limit reached"),
    unavailable("Couldn’t check"), suspended("Paused"), not_supported("Not available")
}

internal data class AccountPhoneNumber(
    val state: NumberAssignment, val number: String?, val canEnsure: Boolean, val releaseOnExpiry: Boolean, val setupToken: String?,
    val calls: NumberReadiness, val outgoingCalls: NumberReadiness, val sendingTexts: NumberReadiness,
    val receivingTexts: NumberReadiness, val receivingFaxes: NumberReadiness,
) {
    val showsReleaseTerms get() = state == NumberAssignment.not_assigned || releaseOnExpiry
    val hasNumberHistory get() = state != NumberAssignment.not_assigned
    fun setupAction(paid: Boolean): AccountPhoneNumberAction? = when {
        !canEnsure -> null
        state == NumberAssignment.not_assigned && paid -> AccountPhoneNumberAction.SetUp(setupToken)
        state == NumberAssignment.pending || state == NumberAssignment.assigned -> AccountPhoneNumberAction.CheckSetup
        else -> null
    }
}

internal fun accountPhoneNumber(value: JSONObject): AccountPhoneNumber {
    val state = NumberAssignment.valueOf(value.strictString("state"))
    val number = value.optionalStrictString("number")
    val numbered = state in setOf(NumberAssignment.assigned, NumberAssignment.suspended, NumberAssignment.release_pending)
    require(numbered == (number != null) && (number == null || validCallingNumber(number)))
    val canEnsure = value.requiredBoolean("can_ensure")
    require(!canEnsure || state in setOf(NumberAssignment.not_assigned, NumberAssignment.pending, NumberAssignment.assigned))
    require(!value.requiredBoolean("can_release") || numbered)
    fun readiness(field: String) = NumberReadiness.valueOf(value.strictString(field)).also {
        require(it != NumberReadiness.ready || state == NumberAssignment.assigned)
    }
    val faxes = readiness("receiving_faxes")
    require(faxes == NumberReadiness.not_supported)
    val releaseOnExpiry = value.has("release_on_expiry") && value.requiredBoolean("release_on_expiry")
    val setupToken = if (value.has("setup_token")) value.strictString("setup_token").also {
        require(state == NumberAssignment.not_assigned && canEnsure && communicationDigest.matches(it))
    } else null
    return AccountPhoneNumber(state, number, canEnsure, releaseOnExpiry, setupToken, readiness("calls"), readiness("outgoing_calls"),
        readiness("text_messages"), readiness("receiving_texts"), faxes)
}
