package com.basstok.app.model


enum class MailboxProvider { google, microsoft }
enum class MailboxConsentState { awaiting_provider, ready, exchanging }

enum class MailboxSetupMethod {
    imap, google, microsoft, unavailable;

    val provider: MailboxProvider? get() = when (this) {
        google -> MailboxProvider.google
        microsoft -> MailboxProvider.microsoft
        else -> null
    }
}
