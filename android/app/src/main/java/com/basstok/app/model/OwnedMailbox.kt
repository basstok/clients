package com.basstok.app.model

import org.json.JSONArray
import org.json.JSONObject


internal data class OwnedMailbox(val id: String, val owner: MemberIdentity)

internal enum class MailFolder(val wire: String) {
    Inbox("inbox"), Archive("archive"), Sent("sent"), Drafts("drafts"), Junk("junk"), Trash("trash");
}

internal data class EmailKey(val id: String, val sequence: ULong) {
    init { require(validCommunicationReference(id) && sequence > 0uL) }
    fun json(): JSONObject = JSONObject().put("email_id", id).sequenceField("sequence", sequence)
}

internal enum class DraftStage { editing, submitting, scheduled, completed, discarded }

internal sealed interface MailDelivery {
    data class Received(val from: String, val recipient: String?, val replyAddresses: List<String>?, val hasReplyTo: Boolean) : MailDelivery
    data class Historical(val from: String, val replyAddresses: List<String>?, val hasReplyTo: Boolean, val kind: String = "") : MailDelivery
    data class Outgoing(val recipients: List<String>, val status: EmailSendStatus, val cc: List<String> = emptyList(), val bcc: List<String> = emptyList()) : MailDelivery
    data class Draft(val value: MailDraft, val creationId: String, val revision: ULong, val stage: DraftStage) : MailDelivery
}

internal data class OwnedEmail(
    val key: EmailKey,
    val thread: String,
    val recordedAtMillis: Long,
    val subject: String,
    val body: String,
    val folder: MailFolder,
    val read: Boolean,
    val starred: Boolean,
    val delivery: MailDelivery,
    val replyTo: List<String>,
    val replyCc: List<String>,
)

// Exact, cosmetic address-book selection, never sender authentication.
internal fun canonicalEmailPhotoAddress(raw: String): String? {
    if (raw.toByteArray().size > 8192 || raw.any(Char::isISOControl)) return null
    val value = raw.trim()
    val parsed = if ('<' in value && value.endsWith('>')) {
        val opening = value.indexOf('<')
        val name = value.substring(0, opening)
        val address = value.substring(opening + 1, value.length - 1)
        if (name.any { it in ">,@" } || '<' in address) return null
        address
    } else value
    val exact = newMessageEmailAddress(parsed)?.takeIf { it == parsed } ?: return null
    return exact.substringBefore('@') + "@" + exact.substringAfter('@').lowercase(java.util.Locale.ROOT)
}

internal val OwnedEmail.contactPhotoAddress: String? get() = when (val kind = delivery) {
    is MailDelivery.Received -> canonicalEmailPhotoAddress(kind.from)
    is MailDelivery.Historical -> kind.from.takeIf { kind.kind == "received" }?.let(::canonicalEmailPhotoAddress)
    is MailDelivery.Outgoing -> (kind.recipients + kind.cc + kind.bcc).singleOrNull()?.let(::canonicalEmailPhotoAddress)
    is MailDelivery.Draft -> null
}

internal data class SavedContactEmailPhoto(val address: String, val contactId: String, val assetId: String)
internal data class SavedContactEmailPhotos(val revision: Long, val items: List<SavedContactEmailPhoto>)

internal fun savedContactEmailPhotos(json: JSONObject, owner: MemberIdentity, addresses: List<String>): SavedContactEmailPhotos {
    require(memberIdentity(json.getJSONObject("owner")) == owner)
    val array = json.getJSONArray("items")
    require(array.length() <= addresses.size)
    val items = List(array.length()) { index ->
        val item = array.getJSONObject(index)
        val address = item.strictString("address")
        val contact = item.strictString("contact_id")
        val asset = item.strictString("asset_id")
        require(address in addresses && Regex("[0-9a-f]{32}").matches(contact) &&
            java.util.UUID.fromString(asset).toString() == asset)
        SavedContactEmailPhoto(address, contact, asset)
    }
    require(items.distinctBy { it.address }.size == items.size)
    return SavedContactEmailPhotos(json.requiredLong("revision", minimum = 0), items)
}

internal data class MailSummary(
    val key: EmailKey,
    val dateMillis: Long,
    val subject: String,
    val snippet: String,
    val folder: MailFolder,
    val read: Boolean,
    val starred: Boolean,
    val correspondent: String,
    val contactPhotoAddress: String?,
)
internal data class MailSummaryPage(val items: List<MailSummary>, val before: ULong?)

private fun mailSummary(row: JSONObject, mailbox: OwnedMailbox): MailSummary {
    require(row.strictString("mailbox_id") == mailbox.id)
    val thread = row.strictString("thread_id")
    val subject = row.strictString("subject")
    val snippet = row.strictString("snippet")
    require(communicationDigest.matches(thread) && subject.toByteArray().size <= 16384 && snippet.toByteArray().size <= 243)
    val organization = row.getJSONObject("organization")
    val delivery = row.getJSONObject("delivery")
    val type = delivery.strictString("type")
    val outgoingRecipients = if (type == "outgoing") delivery.mailAddresses("recipients") else emptyList()
    val correspondent = when (type) {
        "received", "historical" -> delivery.strictString("claimed_from").also { require(it.toByteArray().size <= 8192) }
        "outgoing" -> outgoingRecipients.joinToString(", ")
        "draft" -> delivery.strictString("recipient").also { require(it.toByteArray().size <= 8192) }
        else -> error("Unknown Email delivery")
    }
    val photo = when (type) {
        "received" -> canonicalEmailPhotoAddress(correspondent)
        "historical" -> correspondent.takeIf { delivery.strictString("kind") == "received" }?.let(::canonicalEmailPhotoAddress)
        "outgoing" -> {
            val addresses = outgoingRecipients + delivery.mailAddresses("cc_recipients") + delivery.mailAddresses("bcc_recipients")
            require(addresses.size in 1..20)
            addresses.singleOrNull()?.let(::canonicalEmailPhotoAddress)
        }
        else -> null
    }
    val recorded = row.requiredLong("recorded_at_ms", minimum = 1, maximum = 253402300799999)
    val date = if ((type == "received" || type == "historical") && !delivery.isNull("source_date_ms"))
        delivery.requiredLong("source_date_ms", minimum = -62135596800000, maximum = 253402300799999) else recorded
    return MailSummary(EmailKey(row.strictString("id"), row.positiveSequence("sequence")), date,
        subject, snippet, MailFolder.entries.single { it.wire == organization.strictString("folder") },
        organization.requiredBoolean("read"), organization.requiredBoolean("starred"), correspondent, photo)
}

internal fun mailSummaryPage(
    json: JSONObject, mailbox: OwnedMailbox, previous: ULong?, limit: Int, folder: MailFolder?,
): MailSummaryPage {
    val items = json.getJSONArray("items")
    require(items.length() <= limit)
    val emails = List(items.length()) { mailSummary(items.getJSONObject(it), mailbox) }
    require(emails.distinctBy { it.key.id }.size == emails.size)
    require(emails.zipWithNext().all { (first, next) -> first.key.sequence > next.key.sequence })
    require(emails.all { (previous == null || it.key.sequence < previous) && (folder == null || it.folder == folder) })
    val before = json.optionalSequence("next_before")
    require(before == null || (previous == null || before < previous) && emails.all { before <= it.key.sequence })
    return MailSummaryPage(emails, before)
}

internal data class MailPage(val items: List<OwnedEmail>, val before: ULong?)
internal data class MailSender(val id: String, val address: String, val canSend: Boolean, val method: String)
internal data class MailSending(val senders: List<MailSender>, val defaultId: String?)

internal data class MailDraft(
    val senderId: String = "",
    val to: String = "",
    val subject: String = "",
    val body: String = "",
    val reply: EmailKey? = null,
    val cc: String = "",
    val bcc: String = "",
    val replyTo: String = "",
    val assetIds: List<String> = emptyList(),
) {
    val validForSave: Boolean get() =
        listOf(to, cc, bcc, replyTo).all { field ->
            field.toByteArray().size <= 8192 && field.none(Char::isISOControl)
        } && subject.toByteArray().size <= 512 && body.toByteArray().size <= 16384

    fun json(): JSONObject {
        require(validForSave)
        return JSONObject().put("connection_id", senderId).put("recipient", to)
            .put("subject", subject).put("body", body).put("reply_to", reply?.json())
            .put("cc", cc).put("bcc", bcc).put("reply_to_addresses", replyTo)
            .put("asset_ids", JSONArray(assetIds))
    }
}

internal fun ownedMailbox(json: JSONObject, owner: MemberIdentity): OwnedMailbox {
    val id = json.strictString("id")
    require(validCommunicationReference(id) && memberIdentity(json.getJSONObject("owner")) == owner)
    return OwnedMailbox(id, owner)
}

internal fun ownedEmail(json: JSONObject, mailbox: OwnedMailbox): OwnedEmail {
    val email = json.getJSONObject("email")
    val thread = json.strictString("thread_id")
    require(email.strictString("mailbox_id") == mailbox.id && communicationDigest.matches(thread))
    val body = email.strictString("body")
    val subject = email.strictString("subject")
    require(body.length <= 10 * 1024 * 1024 && subject.length <= 16384)
    val delivery = email.getJSONObject("delivery")
    val organization = email.getJSONObject("organization")
    val addresses = json.optJSONObject("reply_all")
    val kind = when (delivery.strictString("type")) {
        "received" -> MailDelivery.Received(delivery.strictString("claimed_from"), delivery.optionalStrictString("recipient"),
            delivery.optionalMailAddresses("reply_to_addresses"), delivery.has("claimed_reply_to"))
        "historical" -> MailDelivery.Historical(delivery.strictString("claimed_from"),
            delivery.optionalMailAddresses("reply_to_addresses"), delivery.has("claimed_reply_to"), delivery.optionalStrictString("kind").orEmpty())
        "outgoing" -> {
            require(memberIdentity(delivery.getJSONObject("author")) == mailbox.owner)
            MailDelivery.Outgoing(delivery.mailAddresses("recipients"),
                EmailSendStatus.valueOf(delivery.strictString("status")), delivery.optionalMailAddresses("cc_recipients").orEmpty(), delivery.optionalMailAddresses("bcc_recipients").orEmpty())
        }
        "draft" -> MailDelivery.Draft(
            MailDraft(delivery.strictString("connection_id"), delivery.strictString("recipient"), subject, body,
                delivery.optJSONObject("reply_to")?.let { EmailKey(it.strictString("email_id"), it.positiveSequence("sequence")) },
                delivery.optionalStrictString("cc").orEmpty(), delivery.optionalStrictString("bcc").orEmpty(),
                delivery.optionalStrictString("reply_to_addresses").orEmpty(),
                email.getJSONArray("assets").let { assets ->
                    require(assets.length() <= 4)
                    List(assets.length()) { assets.getJSONObject(it).strictString("id") }
                }),
            delivery.strictString("creation_id"),
            delivery.positiveSequence("revision"),
            DraftStage.valueOf(delivery.getJSONObject("state").strictString("type")),
        )
        else -> error("Unknown Email delivery")
    }
    return OwnedEmail(
        EmailKey(email.strictString("id"), email.positiveSequence("sequence")), thread,
        email.requiredLong("recorded_at_ms", minimum = 1, maximum = 253402300799999),
        subject, body, MailFolder.entries.single { it.wire == organization.strictString("folder") },
        organization.requiredBoolean("read"), organization.requiredBoolean("starred"), kind,
        addresses?.mailAddresses("to").orEmpty(), addresses?.mailAddresses("cc").orEmpty(),
    )
}

internal fun mailPage(
    json: JSONObject, mailbox: OwnedMailbox, previous: ULong?, limit: Int, thread: String?, folder: MailFolder?,
): MailPage {
    val items = json.getJSONArray("items")
    require(items.length() <= limit)
    val emails = List(items.length()) { ownedEmail(items.getJSONObject(it), mailbox) }
    require(emails.distinctBy { it.key.id }.size == emails.size)
    require(emails.zipWithNext().all { (first, next) -> first.key.sequence > next.key.sequence })
    require(emails.all {
        (previous == null || it.key.sequence < previous) && (thread == null || it.thread == thread) &&
            (folder == null || it.folder == folder)
    })
    val before = json.optionalSequence("next_before")
    require(before == null || previous == null || before < previous)
    return MailPage(emails, before)
}

internal fun mailSenders(json: JSONObject): MailSending {
    require(json.requiredBoolean("can_manage"))
    val array = json.getJSONArray("senders")
    require(array.length() <= 10)
    val senders = List(array.length()) {
        val sender = array.getJSONObject(it)
        val id = sender.strictString("connection_id")
        val address = sender.strictString("address")
        require(communicationDigest.matches(id) && address.length in 1..254)
        val method = sender.strictString("method")
        require(method in setOf("basstok", "smtp", "google", "microsoft"))
        MailSender(id, address, sender.requiredBoolean("can_send"), method)
    }
    require(senders.distinctBy(MailSender::id).size == senders.size)
    val choice = json.optionalObject("default_sender")
    val default = when (choice?.strictString("type")) {
        "available" -> choice.strictString("connection_id").also { id -> require(senders.any { it.id == id }) }
        "unused" -> senders.singleOrNull { it.method == "basstok" && it.canSend }?.id
        "unavailable", null -> null
        else -> error("Unknown Email sender default")
    }
    return MailSending(senders, default)
}

private fun JSONObject.optionalMailAddresses(field: String): List<String>? = if (has(field)) mailAddresses(field) else null

private fun JSONObject.mailAddresses(field: String): List<String> = getJSONArray(field).let { addresses ->
    require(addresses.length() <= 20)
    List(addresses.length()) { (addresses.get(it) as String).also { address -> require(address.length in 1..254) } }
}
