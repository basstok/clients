package com.basstok.app.model

import org.json.JSONObject


data class MessageSms(val from: String, val to: String, val direction: String, val status: String, val text: String) {
    init {
        require(from.isNotBlank() && to.isNotBlank())
        require(direction in setOf("incoming", "outgoing"))
        require(status in setOf("received", "unconfirmed", "accepted", "sent", "delivered", "failed"))
    }
    fun json() = JSONObject().put("from", from).put("to", to).put("direction", direction).put("status", status).put("text", text)
}

internal fun messageSms(value: JSONObject) = MessageSms(
    value.strictString("from"), value.strictString("to"), value.strictString("direction"), value.strictString("status"),
    value.strictString("text"),
)

data class ChatPhone(
    val number: String?, val provider: String?, val canManage: Boolean, val canSend: Boolean,
    val receiveState: String, val webhookUrl: String?,
    val setup: ChatPhoneSetup? = null,
) {
    init { require(setup == null || canManage && !number.isNullOrBlank()) }
    fun canConfigureReceiving(connectionId: String): Boolean = canManage && number != null &&
        setup?.state == PhoneSetupState.available && setup.connectionId == connectionId
}


enum class PhoneSetupState { unavailable, provider_action, shared_profile, available, configured }
data class ChatPhoneSetup(val connectionId: String, val state: PhoneSetupState) {
    init { require(connectionId.length == 64 && connectionId.all { it in '0'..'9' || it in 'a'..'f' }) }
}

internal fun chatPhone(value: JSONObject) = ChatPhone(
    value.optionalStrictString("number"), value.optionalStrictString("provider"),
    value.requiredBoolean("can_manage"), value.requiredBoolean("can_send"),
    value.strictString("receive_state"), value.optionalStrictString("webhook_url"),
    if (!value.has("setup") || value.isNull("setup")) null else value.getJSONObject("setup").let {
        ChatPhoneSetup(it.strictString("connection_id"), PhoneSetupState.valueOf(it.strictString("state")))
    },
)

sealed interface ChatPhoneAction {
    data object Load : ChatPhoneAction
    class Connect(val number: String, val apiKey: String, val publicKey: String) : ChatPhoneAction
    data object Remove : ChatPhoneAction
    data class Configure(val connectionId: String) : ChatPhoneAction {
        init { require(connectionId.length == 64 && connectionId.all { it in '0'..'9' || it in 'a'..'f' }) }
    }
}
