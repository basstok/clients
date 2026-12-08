package com.basstok.app.model

import org.json.JSONObject


internal data class ChatLocator(val ownerAccountId: String, val chatId: String)

// Exact assigned addresses and full international numbers, never a prefix or
// generic contact presentation. The source session remains the only authority.
internal sealed interface DirectRecipientInput {
    val value: String
    data class Phone(override val value: String) : DirectRecipientInput {
        init { require(validPhoneNumber(value)) }
    }
    data class Address(override val value: String) : DirectRecipientInput {
        init { require(Regex("[a-z]{3,12}@basstok\\.com").matches(value)) }
    }
}

internal fun directRecipientInput(query: String): DirectRecipientInput? {
    newMessagePhoneNumber(query)?.let { return DirectRecipientInput.Phone(it) }
    val address = newMessageEmailAddress(query)?.lowercase(java.util.Locale.ROOT) ?: return null
    return address.takeIf { Regex("[a-z]{3,12}@basstok\\.com").matches(it) }?.let { DirectRecipientInput.Address(it) }
}

internal data class DirectRecipientMatch(
    val input: DirectRecipientInput, val member: MemberIdentity, val displayName: String, val chat: Chat?,
)

internal fun exactPersonalDirectChat(chat: Chat, owner: MemberIdentity, peer: MemberIdentity): Boolean =
    owner.accountId != peer.accountId && !chat.importedHistory &&
        chat.ownerAccountId == minOf(owner.accountId, peer.accountId) &&
        chat.title == null && chat.phoneNumber == null && chat.callingAddress == null &&
        chat.participantIdentities.size == 2 && chat.participantIdentities.toSet() == setOf(owner, peer)

internal fun directRecipientMatch(value: JSONObject, owner: MemberIdentity, input: DirectRecipientInput): DirectRecipientMatch {
    val recipient = value.getJSONObject("recipient")
    val member = memberIdentity(recipient.getJSONObject("member"))
    val name = recipient.strictString("display_name")
    require(member.accountId != owner.accountId && name.isNotBlank() && name.toByteArray().size <= 256)
    val items = value.getJSONArray("items")
    require(items.length() <= 1 && value.isNull("next_offset") && value.isNull("next_cursor"))
    val chat = if (items.length() == 1) qualifiedChat(items.getJSONObject(0)).also {
        require(exactPersonalDirectChat(it, owner, member))
    } else null
    return DirectRecipientMatch(input, member, name, chat)
}

internal fun Chat.locator(routedAccountId: String?): ChatLocator? =
    (ownerAccountId ?: routedAccountId)?.let { ChatLocator(it, id) }

internal fun Chat.canSendTextAs(member: MemberIdentity?): Boolean =
    !importedHistory && ownerAccountId != null && member != null && member in participantIdentities

internal fun Chat.isFormerPersonalDirectFor(member: MemberIdentity?): Boolean {
    if (member == null) return false
    val peer = participantIdentities.singleOrNull { it != member } ?: return false
    return exactPersonalDirectChat(this, member, peer)
}

internal fun Chat.canComposeRestTextAs(member: MemberIdentity?): Boolean =
    canSendTextAs(member) && !isFormerPersonalDirectFor(member)


internal fun Chat.isFormerPersonalGroupFor(member: MemberIdentity?, roomsEligible: Boolean): Boolean =
    roomsEligible && member != null && ownerAccountId == member.accountId && participantIdentities.size > 2 &&
        !importedHistory && phoneNumber == null && callingAddress == null

internal enum class ChatFolder(val wire: String) { Inbox("inbox"), Archive("archive"), Trash("trash") }

internal data class FiledChat(val chat: Chat, val accountId: String, val folder: ChatFolder, val revision: ULong) {
    fun target(): JSONObject = JSONObject().put("type", "chat").put("chat",
        JSONObject().put("chat_id", chat.id).put("owner_account_id", accountId))
}
internal data class FiledChats(val items: List<FiledChat>, val cursor: String?)

internal fun qualifiedChat(value: JSONObject, expectedAccount: String? = null): Chat {
    val account = value.strictString("owner_account_id")
    require(expectedAccount == null || expectedAccount == account)
    val members = value.getJSONArray("participants")
    require(members.length() <= 32)
    val identities = List(members.length()) { memberIdentity(members.getJSONObject(it).getJSONObject("member")) }
    require(identities.distinct().size == identities.size)
    require(identities.isNotEmpty())
    val presentations = value.getJSONArray("participant_members")
    require(presentations.length() <= 32)
    val people = List(presentations.length()) { index ->
        val entry = presentations.getJSONObject(index)
        val identity = memberIdentity(entry.getJSONObject("member"))
        require(identity in identities)
        Participant(identity.memberId, entry.strictString("display_name"), entry.optionalStrictString("handle"), identity.accountId)
    }
    require(people.distinctBy(Participant::identity).size == people.size)
    val form = value.getJSONObject("form")
    val live = when (form.strictString("type")) {
        "live" -> true
        "imported_history" -> { require(memberIdentity(form.getJSONObject("owner")) in identities); false }
        else -> error("Unknown Chat form")
    }
    val id = value.strictString("id")
    require(validCommunicationReference(id))
    val creator = value.optionalObject("created_by")?.let(::memberIdentity)
    return Chat(
        id = id, title = value.optionalStrictString("title"), participantIds = identities.map { it.memberId },
        createdByMemberId = creator?.takeIf { it.accountId == account }?.memberId,
        createdAt = value.optionalStrictString("created_at"), assetIds = emptyList(), participants = people,
        latestMessage = value.optionalObject("latest_message")?.let(::wireMessage),
        attribution = value.optionalStrictString("attribution"),
        phoneNumber = if (live) form.optionalStrictString("phone_number") else null,
        callingAddress = if (live) form.optionalStrictString("calling_address") else null,
        importedHistory = !live, ownerAccountId = account, participantIdentities = identities, createdBy = creator,
    )
}

internal fun filedChats(value: JSONObject, owner: MemberIdentity, folder: ChatFolder, cursor: String?): FiledChats {
    require(memberIdentity(value.getJSONObject("owner")) == owner)
    val array = value.getJSONArray("items")
    require(array.length() <= 50)
    val items = buildList {
        repeat(array.length()) { index ->
            val item = array.getJSONObject(index)
            val target = item.getJSONObject("target")
            val kind = target.strictString("type")
            if (kind != "chat") {
                require(kind in setOf("linked_website", "saved_group", "xenforo_conversation", "phone_texts", "phone_faxes"))
                return@repeat
            }
            val locator = target.getJSONObject("chat")
            val account = locator.strictString("owner_account_id")
            val selected = qualifiedChat(item.getJSONObject("chat"), account)
            require(locator.strictString("chat_id") == selected.id && owner in selected.participantIdentities &&
                item.strictString("folder") == folder.wire)
            add(FiledChat(selected, account, folder, item.unsignedInteger("revision")))
        }
    }
    require(items.distinctBy { it.accountId to it.chat.id }.size == items.size)
    return FiledChats(items, boundedContinuation(value.optionalStrictString("next_cursor"), cursor))
}

internal fun JSONObject.unsignedInteger(field: String): ULong =
    requireNotNull((get(field) as? Number)?.toString()?.toULongOrNull())
