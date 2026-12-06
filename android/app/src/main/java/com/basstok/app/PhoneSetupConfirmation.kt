package com.basstok.app

import com.basstok.app.model.ChatPhone


internal data class PhoneSetupConfirmation(
    val chatId: String,
    val connectionId: String,
    val fence: PresentationAuthorityFence,
) {
    fun accepts(phone: ChatPhone?, selectedChatId: String?, participant: Boolean,
        currentFence: PresentationAuthorityFence): Boolean = participant && selectedChatId == chatId &&
        fence == currentFence && phone?.canConfigureReceiving(connectionId) == true
}
