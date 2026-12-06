package com.basstok.app.api

import com.basstok.app.model.*
import org.json.JSONObject
import java.util.UUID

private const val MailboxPath = "/api/v1/mailbox"
private const val MaximumEmailResponse = 24 * 1024 * 1024

internal suspend fun BasstokApi.ownedMailbox(owner: MemberIdentity, create: Boolean = false): OwnedMailbox =
    ownedMailbox(
        if (create) request(MailboxPath, method = "POST", body = JSONObject(), auth = true)
        else request(MailboxPath, auth = true), owner,
    )

internal suspend fun BasstokApi.mailSummaries(
    mailbox: OwnedMailbox, folder: MailFolder, query: String, before: ULong?,
): MailSummaryPage {
    require(query.toByteArray().size <= 512 && query.none(Char::isISOControl))
    val limit = 20
    val result = request("$MailboxPath/email-summaries", auth = true, maximumResponseBytes = 2 * 1024 * 1024,
        query = mapOf("folder" to folder.wire, "q" to query.ifEmpty { null },
            "before_sequence" to before?.toString(), "limit" to limit))
    return mailSummaryPage(result, mailbox, before, limit, folder)
}

internal suspend fun BasstokApi.ownedEmails(
    mailbox: OwnedMailbox, thread: String, before: ULong? = null,
): MailPage {
    val limit = 20
    val result = request("$MailboxPath/emails", auth = true, maximumResponseBytes = MaximumEmailResponse,
        query = mapOf("thread_id" to thread, "before_sequence" to before?.toString(), "limit" to limit))
    return mailPage(result, mailbox, before, limit, thread, null)
}

private fun emailPath(email: EmailKey): String = "$MailboxPath/emails/${BasstokEndpoint.pathSegment(email.id)}"
private fun draftPath(email: EmailKey): String = "$MailboxPath/drafts/${BasstokEndpoint.pathSegment(email.id)}"

internal suspend fun BasstokApi.exactEmail(mailbox: OwnedMailbox, key: EmailKey): OwnedEmail =
    ownedEmail(request(emailPath(key), auth = true, maximumResponseBytes = MaximumEmailResponse,
        query = mapOf("sequence" to key.sequence.toString())), mailbox).also { require(it.key == key) }

internal suspend fun BasstokApi.readEmail(mailbox: OwnedMailbox, email: OwnedEmail): OwnedEmail =
    ownedEmail(request("${emailPath(email.key)}/read", method = "POST", auth = true,
        maximumResponseBytes = MaximumEmailResponse,
        body = JSONObject().sequenceField("sequence", email.key.sequence).put("read", true)), mailbox)
        .also { require(it.key == email.key && it.read) }

internal suspend fun BasstokApi.moveEmail(mailbox: OwnedMailbox, email: OwnedEmail, folder: MailFolder): OwnedEmail =
    ownedEmail(request("${emailPath(email.key)}/folder", method = "POST", auth = true,
        maximumResponseBytes = MaximumEmailResponse,
        body = JSONObject().sequenceField("sequence", email.key.sequence).put("folder", folder.wire)), mailbox)
        .also { require(it.key == email.key && it.folder == folder) }

internal suspend fun BasstokApi.mailSenders(): MailSending =
    mailSenders(request("$MailboxPath/sending", auth = true))

internal suspend fun BasstokApi.saveMailDraft(
    mailbox: OwnedMailbox, initial: OwnedEmail?, creation: UUID, draft: MailDraft,
): OwnedEmail {
    val saved = initial?.delivery as? MailDelivery.Draft
    val encoded = draft.json()
    val result = if (initial == null) {
        request("$MailboxPath/drafts", method = "POST", auth = true, body = encoded, idempotencyKey = creation.toString())
    } else {
        require(saved != null && saved.stage == DraftStage.editing && saved.creationId == creation.toString())
        try {
            request(draftPath(initial.key), method = "PUT", auth = true, body = draftRevision(initial, saved).put("input", encoded))
        } catch (error: ApiFailure) {
            if (error.status != 409 || error.code == "update_in_progress") throw error
            val existing = exactEmail(mailbox, initial.key)
            val change = existing.delivery as? MailDelivery.Draft
            if (change?.revision == saved.revision + 1uL && change.stage == DraftStage.editing &&
                change.value == draft && change.creationId == creation.toString()) return existing
            throw error
        }
    }
    return ownedEmail(result, mailbox).also {
        val admitted = it.delivery as? MailDelivery.Draft
        require(admitted != null && admitted.creationId == creation.toString() && admitted.stage == DraftStage.editing &&
            admitted.value == draft && (initial == null || it.key == initial.key))
    }
}

private fun draftRevision(email: OwnedEmail, draft: MailDelivery.Draft) =
    JSONObject().sequenceField("sequence", email.key.sequence).sequenceField("revision", draft.revision)

internal suspend fun BasstokApi.discardMailDraft(mailbox: OwnedMailbox, email: OwnedEmail) {
    val draft = email.delivery as MailDelivery.Draft
    val result = ownedEmail(request("${draftPath(email.key)}/discard", method = "POST", auth = true,
        body = draftRevision(email, draft)), mailbox)
    require(result.key == email.key && (result.delivery as? MailDelivery.Draft)?.stage == DraftStage.discarded)
}

internal suspend fun BasstokApi.submitMailDraft(mailbox: OwnedMailbox, email: OwnedEmail, inspect: Boolean): OwnedEmail {
    val draft = email.delivery as MailDelivery.Draft
    require(if (inspect) draft.stage in setOf(DraftStage.submitting, DraftStage.scheduled, DraftStage.completed)
        else draft.stage == DraftStage.editing)
    val task = if (inspect) "check" else "send"
    val result = ownedEmail(request("${draftPath(email.key)}/$task", method = "POST", auth = true,
        body = draftRevision(email, draft)), mailbox)
    when (val delivery = result.delivery) {
        is MailDelivery.Draft -> require(inspect && result.key == email.key &&
            delivery.creationId == draft.creationId && delivery.revision == draft.revision)
        is MailDelivery.Outgoing -> require(result.key.id != email.key.id && result.key.sequence > email.key.sequence)
        else -> error("Invalid Email submission response")
    }
    return result
}
