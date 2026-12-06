package com.basstok.app.model

import org.json.JSONObject


data class VerifiedPhone(val phoneNumber: String, val countryCode: String, val verifiedAt: String)
data class PendingPhone(val verificationId: String, val phoneNumber: String, val expiresAt: String)
data class MemberPhone(
    val available: Boolean,
    val allowedCountries: List<String>,
    val verifiedPhone: VerifiedPhone? = null,
    val pending: PendingPhone? = null,
) {
    val canVerify: Boolean get() = available && allowedCountries.size in 1..3 &&
        allowedCountries.distinct().size == allowedCountries.size && allowedCountries.all { it in listOf("US", "PY", "DE") }
    fun acceptsNumber(value: String): Boolean = canVerify && validPhoneNumber(value) && allowedCountries.any {
        when (it) {
            "US" -> value.startsWith("+1") && value.length == 12
            "PY" -> value.startsWith("+595") && value.length > 4
            "DE" -> value.startsWith("+49") && value.length > 3
            else -> false
        }
    }
}

fun validPhoneNumber(value: String): Boolean = value.matches(Regex("\\+[1-9][0-9]{6,14}"))
fun validPhoneCode(value: String): Boolean = value.matches(Regex("[0-9]{6}"))

fun accountPhone(value: JSONObject): MemberPhone = MemberPhone(
    value.getBoolean("available"),
    value.getJSONArray("allowed_countries").let { countries -> List(countries.length()) { countries.getString(it) } },
    value.optJSONObject("verified_phone")?.let {
        VerifiedPhone(it.getString("phone_number"), it.getString("country_code"), it.getString("verified_at"))
    },
    value.optJSONObject("pending")?.let {
        PendingPhone(it.getString("verification_id"), it.getString("phone_number"), it.getString("expires_at"))
    },
)

sealed interface AccountPhoneAction {
    data object Load : AccountPhoneAction
    data class Request(val number: String) : AccountPhoneAction
    data class Complete(val verificationId: String, val code: String) : AccountPhoneAction
    data object Remove : AccountPhoneAction
}
