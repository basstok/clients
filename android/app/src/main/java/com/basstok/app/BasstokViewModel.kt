package com.basstok.app

// Cross-surface semantic anchors (non-executable; see
// docs/product-decisions.md):
















import android.app.Application
import android.content.Intent
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.basstok.app.api.*
import com.basstok.app.model.*
import com.basstok.app.secure.XmppChatSelection
import com.basstok.app.secure.XmppAccessUnavailable
import com.basstok.app.secure.XmppEncrypted
import com.basstok.app.secure.XmppHistoryBlockStore
import com.basstok.app.secure.XmppHistoryKeyProvider
import com.basstok.app.secure.XmppHistoryOutcome
import com.basstok.app.secure.XmppHistoryOwner
import com.basstok.app.secure.XmppInstallation
import com.basstok.app.secure.XmppHistoryPosition
import com.basstok.app.secure.XmppKnownHistory
import com.basstok.app.secure.XmppLocalLogin
import com.basstok.app.secure.XmppPrivateChat
import com.basstok.app.secure.XmppRemoteBundle
import com.basstok.app.secure.XmppRoomChat
import com.basstok.app.secure.XmppRoomSelection
import com.basstok.app.secure.XmppStream
import com.basstok.app.secure.XmppWire
import com.basstok.app.session.ClientSettings
import java.io.File
import java.util.concurrent.atomic.AtomicLong
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

enum class Destination { Basstok, Home, Messages, Calls, Contacts, Communities, You, Activity, Search, Email }

internal val ApiFailure.isDefinitivePresentationClosure: Boolean
    get() = (status == 403 && code != "member_admission_required") || status == 404

internal enum class RejectedMutationTargetState {
    Readable,
    DefinitivelyClosed,
    Inconclusive,
    SessionChanged,
}

/**
 * A mutation-shaped 403/404 proves only that the action was rejected. The
 * owning resource is closed only when an exact read under the same session
 * independently returns a definitive closure.
 */
internal suspend fun recheckRejectedMutationTarget(
    expectedSessionGeneration: Long,
    currentSessionGeneration: () -> Long,
    readTarget: suspend () -> Unit,
): RejectedMutationTargetState {
    if (currentSessionGeneration() != expectedSessionGeneration) {
        return RejectedMutationTargetState.SessionChanged
    }
    return try {
        readTarget()
        if (currentSessionGeneration() == expectedSessionGeneration) {
            RejectedMutationTargetState.Readable
        } else {
            RejectedMutationTargetState.SessionChanged
        }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (failure: ApiFailure) {
        when {
            currentSessionGeneration() != expectedSessionGeneration ->
                RejectedMutationTargetState.SessionChanged
            failure.isDefinitivePresentationClosure ->
                RejectedMutationTargetState.DefinitivelyClosed
            else -> RejectedMutationTargetState.Inconclusive
        }
    } catch (_: Exception) {
        if (currentSessionGeneration() == expectedSessionGeneration) {
            RejectedMutationTargetState.Inconclusive
        } else {
            RejectedMutationTargetState.SessionChanged
        }
    }
}

internal data class PresentationAuthorityFence(
    val presentationGeneration: Long,
    val sessionGeneration: Long,
) {
    fun accepts(
        presentationGeneration: Long,
        sessionGeneration: Long,
    ): Boolean =
        this.presentationGeneration == presentationGeneration &&
            this.sessionGeneration == sessionGeneration

    fun acceptsSession(sessionGeneration: Long): Boolean =
        this.sessionGeneration == sessionGeneration
}

internal suspend fun expireExactSession(
    rejectedSession: OriginSession,
    currentSession: () -> OriginSession?,
    expire: suspend () -> Unit,
): Boolean {
    if (currentSession() != rejectedSession) return false
    expire()
    return true
}

internal fun requiresPrivateStatePurgeBeforeCommunityAdmission(
    previousOrigin: String,
    previousAccountId: String?,
    nextOrigin: String,
    nextAccountId: String,
    quarantinedAccountId: String?,
): Boolean = previousOrigin.isNotBlank() &&
    (previousOrigin != nextOrigin ||
        previousAccountId != null && previousAccountId != nextAccountId) ||
    quarantinedAccountId != null &&
        quarantinedAccountId != nextAccountId

data class AppState(
    val phoneVerificationRequired: Boolean = false,
    val serverUrl: String = "",
    val accountId: String? = null,
    val account: Account? = null,
    val memberId: String? = null,
    val destination: Destination = Destination.Messages,
    val contents: List<ContentSummary> = emptyList(),
    val selectedLabelId: String? = null,
    val contentNextOffset: Long? = null,
    val labels: List<Label> = emptyList(),
    val selectedContent: Content? = null,
    val contentCapabilities: ContentCapabilities? = null,
    val comments: List<Comment> = emptyList(),
    val commentNextOffset: Long? = null,
    val highlightedCommentId: String? = null,
    val chats: List<Chat> = emptyList(),
    val chatNextOffset: Long? = null,
    val selectedChat: Chat? = null,
    val messages: List<Message> = emptyList(),
    val messageNextOffset: Long? = null,
    val highlightedMessageId: String? = null,
    // Foreground presentation only. This is intentionally absent from the
    // disposable snapshot and every canonical model.
    val someoneTypingInSelectedChat: Boolean = false,
    val assets: Map<String, Asset> = emptyMap(),
    val notifications: List<Notification> = emptyList(),
    val notificationNextOffset: Long? = null,
    val searchResults: List<SearchHit> = emptyList(),
    val searchQuery: String = "",
    val searchNextOffset: Long? = null,
    val memberConnections: List<MemberConnection> = emptyList(),
    val memberConnectionsLoaded: Boolean = false,
    val connectionMutationMemberId: String? = null,
    val accountSafety: MemberSafety? = null,
    val accountSecurity: AccountSecurityState = AccountSecurityState(),
    val busy: Boolean = false,
    val refreshing: Boolean = false,
    val offline: Boolean = false,
    val error: String? = null,
    val notice: String? = null,
    // One foreground admission handoff, never included in the saved presentation.
    val initialPersonalWelcome: Boolean = false,
) {
    val resolvedAccountId: String? get() = accountId ?: account?.id
    val connected: Boolean get() = serverUrl.isNotBlank() && resolvedAccountId != null
    val signedIn: Boolean get() = memberId != null && !phoneVerificationRequired
}

// Only the verified personal creation
// branch can arm this route. The current admitted owner and Terms still govern it.
internal val AppState.initialPersonalWelcomeReady: Boolean
    get() = initialPersonalWelcome && signedIn && account != null &&
        accountSafety?.let { it.termsAccepted && !it.pendingInitialFounder } == true &&
        destination == Destination.Communities

internal val AppState.initialPersonalWelcomeAwaitingTerms: Boolean
    get() = initialPersonalWelcome && signedIn && account != null &&
        accountSafety?.let { !it.termsAccepted && !it.pendingInitialFounder } == true

internal fun AppState.withInitialPersonalWelcome(created: Boolean): AppState {
    val pending = created && signedIn && account != null && accountSafety?.pendingInitialFounder == false
    return copy(initialPersonalWelcome = pending,
        destination = if (pending && accountSafety?.termsAccepted == true) Destination.Communities else destination)
}

internal fun AppState.withAcceptedEntryTerms(safety: MemberSafety): AppState {
    val pending = initialPersonalWelcome && signedIn && account != null && !safety.pendingInitialFounder
    return copy(accountSafety = safety, initialPersonalWelcome = pending,
        destination = if (pending && safety.termsAccepted && destination == Destination.Messages)
            Destination.Communities else destination)
}

internal enum class ContentReplyAvailability {
    Available,
    Unavailable,
}

internal fun AppState.contentReplyAvailability(): ContentReplyAvailability = when {
    selectedContent == null || contentCapabilities?.canComment != true || !signedIn ->
        ContentReplyAvailability.Unavailable
    else -> ContentReplyAvailability.Available
}

internal fun AppState.enterContentDetail(
    content: Content?,
    commentId: String?,
    capabilities: ContentCapabilities? = null,
): AppState {
    val retainsSelectedContent = content != null && selectedContent?.id == content.id
    return copy(
        destination = Destination.Home,
        selectedContent = content,
        contentCapabilities = capabilities,
        comments = if (retainsSelectedContent) comments else emptyList(),
        commentNextOffset = if (retainsSelectedContent) commentNextOffset else null,
        highlightedCommentId = commentId,
        selectedChat = null,
        messages = emptyList(),
        messageNextOffset = null,
        highlightedMessageId = null,
        memberConnections = emptyList(),
        memberConnectionsLoaded = false,
        connectionMutationMemberId = null,
    )
}

internal fun AppState.enterChatDetail(
    chat: Chat?,
    messageId: String?,
): AppState {
    val retainsSelectedChat = chat != null && selectedChat?.id == chat.id && selectedChat?.ownerAccountId == chat.ownerAccountId
    return copy(
        destination = Destination.Messages,
        selectedChat = chat,
        messages = if (retainsSelectedChat) messages else emptyList(),
        messageNextOffset = if (retainsSelectedChat) messageNextOffset else null,
        highlightedMessageId = messageId,
        selectedContent = null,
        contentCapabilities = null,
        comments = emptyList(),
        commentNextOffset = null,
        highlightedCommentId = null,
        memberConnections = emptyList(),
        memberConnectionsLoaded = false,
        connectionMutationMemberId = null,
    )
}

internal fun AppState.withContentPresentationRevoked(contentId: String): AppState {
    // A cold deep link has no resident selected Content until its point read
    // completes. With no other selected Content, retained detail fields still
    // belong to the closed target and must be discarded too.
    val revokesSelected = selectedContent == null || selectedContent.id == contentId
    return copy(
        contents = contents.filterNot { it.id == contentId },
        selectedContent = if (revokesSelected) null else selectedContent,
        contentCapabilities = if (revokesSelected) null else contentCapabilities,
        comments = if (revokesSelected) emptyList() else comments,
        commentNextOffset = if (revokesSelected) null else commentNextOffset,
        highlightedCommentId = if (revokesSelected) null else highlightedCommentId,
        // Asset ownership is not retained as a separate client index. Emptying
        // this disposable cache is the only complete bounded purge; still-
        // authorized assets hydrate again from their owning presentation.
        assets = emptyMap(),
        notifications = notifications.filterNot { it.contentId == contentId },
        searchResults = searchResults.filterNot { it.contentId == contentId },
    )
}

internal fun AppState.withChatPresentationRevoked(
    chatId: String, ownerAccountId: String? = resolvedAccountId,
): AppState {
    val target = ownerAccountId?.let { ChatLocator(it, chatId) }
    fun matches(chat: Chat): Boolean =
        if (target == null) chat.id == chatId else chat.locator(resolvedAccountId) == target
    // A cold exact link has no selected Chat until its point read finishes.
    val revokesSelected = selectedChat == null || matches(selectedChat)
    return copy(
        chats = chats.filterNot(::matches),
        selectedChat = if (revokesSelected) null else selectedChat,
        messages = if (revokesSelected) emptyList() else messages,
        messageNextOffset = if (revokesSelected) null else messageNextOffset,
        highlightedMessageId = if (revokesSelected) null else highlightedMessageId,
        someoneTypingInSelectedChat = if (revokesSelected) {
            false
        } else {
            someoneTypingInSelectedChat
        },
        memberConnections = if (revokesSelected) emptyList() else memberConnections,
        memberConnectionsLoaded = if (revokesSelected) false else memberConnectionsLoaded,
        connectionMutationMemberId = if (revokesSelected) {
            null
        } else {
            connectionMutationMemberId
        },
        // Asset ownership is not retained as a separate client index. Emptying
        // this disposable cache is the only complete bounded purge; still-
        // authorized assets hydrate again from their owning presentation.
        assets = emptyMap(),
        notifications = notifications.filterNot { it.chatId == chatId },
    )
}

internal fun AppState.withAccountPresentationRevoked(): AppState = copy(
    phoneVerificationRequired = false,
    initialPersonalWelcome = false,
    account = null,
    memberId = null,
    destination = Destination.Messages,
    contents = emptyList(),
    selectedLabelId = null,
    contentNextOffset = null,
    labels = emptyList(),
    selectedContent = null,
    contentCapabilities = null,
    comments = emptyList(),
    commentNextOffset = null,
    highlightedCommentId = null,
    chats = emptyList(),
    chatNextOffset = null,
    selectedChat = null,
    messages = emptyList(),
    messageNextOffset = null,
    highlightedMessageId = null,
    someoneTypingInSelectedChat = false,
    assets = emptyMap(),
    notifications = emptyList(),
    notificationNextOffset = null,
    searchResults = emptyList(),
    searchQuery = "",
    searchNextOffset = null,
    memberConnections = emptyList(),
    memberConnectionsLoaded = false,
    connectionMutationMemberId = null,
    accountSafety = null,
    accountSecurity = AccountSecurityState(),
    offline = false,
)

internal fun AppState.disposableSnapshotJson(accountId: String): JSONObject {
    val value = JSONObject()
        .put("account_id", accountId)
        .put("member_id", memberId)
        .put("destination", destination.name)
        .put("labels", JSONArray(labels.map {
            JSONObject().put("id", it.id).put("name", it.name)
        }))
        .put("contents", JSONArray(contents.take(60).map(ContentSummary::summaryJson)))
        .put("selected_label_id", selectedLabelId)
        .put("content_next_offset", contentNextOffset)
        .put("selected_content", selectedContent?.json())
        .put("comments", JSONArray(comments.take(100).map(Comment::json)))
        .put("comment_next_offset", commentNextOffset)
        .put("chats", JSONArray(chats.take(100).map(Chat::json)))
        .put("chat_next_offset", chatNextOffset)
        .put("selected_chat", selectedChat?.json())
        // Optimistic placeholders belong to the qualified outbox. A received
        // server receipt may remain visible even when its delivery is uncertain.
        .put("messages", JSONArray(messages.filterNot {
            (it.pending || it.failed) && it.createdAt == null
        }.takeLast(100).map(Message::json)))
        .put("message_next_offset", messageNextOffset)
        .put("assets", JSONArray(assets.values.take(200).map(Asset::json)))
        .put("notifications", JSONArray(notifications.take(100).map(Notification::json)))
        .put("notification_next_offset", notificationNextOffset)
        .put("member_safety", accountSafety?.let {
            JSONObject()
                .put("required_terms_version", it.requiredTermsVersion)
                .put("accepted_terms_version", it.acceptedTermsVersion)
                .put(
                    "blocked_members",
                    JSONArray(it.blockedMembers.map(MemberIdentity::json)),
                )
                .put("deletion_requested_at", it.deletionRequestedAt)
                .put("recovery_email", it.recoveryEmail)
                .put("recovery_email_verified_at", it.recoveryEmailVerifiedAt)
                .put("has_passkey", it.hasPasskey)
                .put("can_read_administration", it.canReadAdministration)
                .put("pending_initial_founder", it.pendingInitialFounder)
                .put("can_use_managed_phone", it.canUseManagedPhone)
        })
    account?.let { account ->
        value
            .put("account_name", account.name)
            .put(
                "account_system_labels",
                JSONArray(account.systemLabels.map(SystemLabel::wire)),
            )
    }
    return value
}

internal fun decodeDisposableSnapshot(
    encoded: String,
    serverUrl: String,
    session: OriginSession?,
    verifiedMemberId: String? = null,
    expectedAccountId: String? = null,
): AppState? = runCatching {
    val value = JSONObject(encoded)
    val accountId = value.getString("account_id")
    require(expectedAccountId == null ||
        accountId == expectedAccountId) {
        localized("The saved presentation belongs to a different Account.")
    }
    val sessionMatches = session?.origin == serverUrl
    val storedMemberId = value.optionalString("member_id")
    if (storedMemberId != null &&
        (!sessionMatches || storedMemberId != verifiedMemberId)) {
        return@runCatching AppState(
            serverUrl = serverUrl,
            accountId = accountId,
            offline = true,
        )
    }
    val account = value.optionalString("account_name")
        ?.takeIf { sessionMatches }
        ?.let { name ->
            Account(
                accountId,
                name,
                value.optJSONArray("account_system_labels")?.let { labels ->
                    buildList(labels.length()) {
                        repeat(labels.length()) {
                            add(SystemLabel.fromWire(labels.getString(it)))
                        }
                    }
                }.orEmpty(),
            )
        }
    val memberId = storedMemberId.takeIf { sessionMatches }
    val selectedContent = value.optJSONObject("selected_content")?.let(::content)
    val selectedChat = value.optJSONObject("selected_chat")?.let(::snapshotChat)
    AppState(
        serverUrl = serverUrl,
        accountId = accountId,
        account = account,
        memberId = memberId,
        destination = runCatching {
            Destination.valueOf(value.optString("destination", Destination.Messages.name))
        }.getOrDefault(Destination.Messages),
        contents = value.items("contents", ::contentSummary),
        labels = if (sessionMatches) value.items("labels", ::label) else emptyList(),
        selectedLabelId = value.optionalString("selected_label_id"),
        contentNextOffset = value.optionalLong("content_next_offset"),
        selectedContent = selectedContent,
        comments = selectedContent?.let { value.items("comments", ::comment) }.orEmpty(),
        commentNextOffset = value.optionalLong("comment_next_offset"),
        chats = if (memberId != null) value.items("chats", ::snapshotChat) else emptyList(),
        chatNextOffset = value.optionalLong("chat_next_offset"),
        selectedChat = if (memberId != null) selectedChat else null,
        messages = if (memberId != null && selectedChat != null)
            value.items("messages", ::message)
        else emptyList(),
        messageNextOffset = value.optionalLong("message_next_offset"),
        assets = value.items("assets", ::asset).associateBy(Asset::id),
        notifications = if (memberId != null)
            value.items("notifications", ::notification)
        else emptyList(),
        notificationNextOffset = value.optionalLong("notification_next_offset"),
        accountSafety = if (memberId != null)
            value.optJSONObject("member_safety")?.let(::accountSafety)
        else null,
        offline = true,
    )
}.getOrNull()

internal fun disposableSnapshotMemberId(encoded: String): String? = runCatching {
    JSONObject(encoded).optionalString("member_id")
}.getOrNull()

internal fun disposableSnapshotAccountId(encoded: String): String? = runCatching {
    JSONObject(encoded).getString("account_id")
}.getOrNull()

internal class SnapshotWriteFence {
    private val mutex = Mutex()
    private var persistedGeneration = 0L

    suspend fun commit(generation: Long, write: suspend () -> Unit) {
        mutex.withLock {
            if (generation < persistedGeneration) return
            write()
            persistedGeneration = generation
        }
    }
}

internal class DetailLoadFence {
    private var generation = 0L

    fun begin(): Long = ++generation

    fun invalidate() {
        ++generation
    }

    fun accepts(candidate: Long): Boolean = candidate == generation
}

internal enum class PendingWriteKind { Comment, Message, SipMessage }

internal enum class ChatForegroundAction {
    ShowTyping,
    ClearTypingAndReconcile,
    Reconcile,
    RevokeAccess,
    ExpireSession,
    Ignore,
}

internal fun chatForegroundAction(type: String): ChatForegroundAction = when (type) {
    "typing" -> ChatForegroundAction.ShowTyping
    "message", "ready", "reset" -> ChatForegroundAction.ClearTypingAndReconcile
    "access-revoked", "resource-unavailable" -> ChatForegroundAction.RevokeAccess
    "authentication-expired" -> ChatForegroundAction.ExpireSession
    "retry" -> ChatForegroundAction.Ignore
    else -> ChatForegroundAction.Reconcile
}

internal class ChatTypingPulseThrottle(
    private val minimumIntervalMillis: Long = 2_000L,
    private val elapsedMillis: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private var chatId: String? = null
    private var previousText = ""
    private var lastPulseMillis: Long? = null

    init {
        require(minimumIntervalMillis > 0)
    }

    fun onTextChanged(selectedChatId: String, text: String): Boolean {
        require(selectedChatId.isNotBlank())
        if (chatId != selectedChatId) {
            chatId = selectedChatId
            previousText = ""
            lastPulseMillis = null
        }
        if (text == previousText) return false
        previousText = text
        if (text.isBlank()) return false

        val now = elapsedMillis()
        val previousPulse = lastPulseMillis
        if (previousPulse != null && now >= previousPulse &&
            now - previousPulse < minimumIntervalMillis) return false
        lastPulseMillis = now
        return true
    }

    fun reset() {
        chatId = null
        previousText = ""
        lastPulseMillis = null
    }
}

internal data class PendingWrite(
    val communityOrigin: String,
    val accountId: String,
    val kind: PendingWriteKind,
    val ownerId: String,
    val id: String,
    val body: String,
    val authorMemberId: String,
    val parentId: String? = null,
    val attachmentUris: List<String> = emptyList(),
    val attachmentUploadKeys: List<String> = emptyList(),
    val assetIds: List<String> = emptyList(),
    val sipRecipient: String? = null,
    val sipMessageId: String? = null,
    val chatOwnerAccountId: String? = null,
) {
    val chatTarget: ChatLocator? get() =
        if (isChatWrite) ChatLocator(chatOwnerAccountId ?: accountId, ownerId) else null
    val allowsAutomaticDelivery: Boolean get() = kind != PendingWriteKind.SipMessage
    val isRetiredPrivateText: Boolean get() = kind == PendingWriteKind.Message &&
        chatOwnerAccountId != null && chatOwnerAccountId != accountId
    val isChatWrite: Boolean get() = kind != PendingWriteKind.Comment
    fun matchesMessage(id: String): Boolean = id == this.id || id == sipMessageId
    fun retainsSipRetry(message: Message): Boolean = sipRecipient != null && message.sip?.status == "unconfirmed"
    fun conflictsWithSipSubmission(candidate: PendingWrite): Boolean =
        kind == PendingWriteKind.SipMessage && candidate.kind == PendingWriteKind.SipMessage &&
            ownerId == candidate.ownerId && sipRecipient == candidate.sipRecipient && body == candidate.body &&
            belongsTo(candidate.communityOrigin, candidate.accountId, candidate.authorMemberId)
    fun belongsTo(
        origin: String?,
        accountId: String?,
        memberId: String?,
    ): Boolean = origin == communityOrigin &&
        accountId == this.accountId && memberId == authorMemberId
}

private const val MaximumPendingWrites = 32
private const val MaximumPendingWriteBytes = 512 * 1024

private fun validPendingWrite(value: PendingWrite): Boolean =
    (if (value.kind != PendingWriteKind.SipMessage) value.sipRecipient == null && value.sipMessageId == null else
        value.sipRecipient != null && validSipRecipient(value.sipRecipient) && validSipText(value.body) &&
            runCatching { UUID.fromString(value.id).toString() == value.id }.getOrDefault(false) &&
            value.parentId == null && value.attachmentUris.isEmpty() && value.assetIds.isEmpty() &&
            (value.sipMessageId == null || value.sipMessageId.isNotBlank() && value.sipMessageId.length <= 256)) &&
    (value.chatOwnerAccountId == null || value.kind == PendingWriteKind.Message &&
        validAccountIdentity(value.chatOwnerAccountId) &&
        (value.chatOwnerAccountId == value.accountId || value.attachmentUris.isEmpty() && value.assetIds.isEmpty())) &&
    value.communityOrigin.isNotBlank() && value.communityOrigin.length <= 2_048 &&
        validAccountIdentity(value.accountId) &&
        value.ownerId.isNotBlank() && value.ownerId.length <= 256 &&
        value.id.isNotBlank() && value.id.length <= 128 &&
        value.body.toByteArray(Charsets.UTF_8).size <= 256 * 1024 &&
        validMemberIdentity(value.authorMemberId) &&
        (value.parentId == null ||
            value.parentId.isNotBlank() && value.parentId.length <= 256) &&
        value.attachmentUris.size <= 8 &&
        value.attachmentUris.distinct().size == value.attachmentUris.size &&
        value.attachmentUris.all { it.isNotBlank() && it.length <= 8_192 } &&
        value.attachmentUploadKeys.size == value.attachmentUris.size &&
        value.attachmentUploadKeys.distinct().size ==
            value.attachmentUploadKeys.size &&
        value.attachmentUploadKeys.all { it.isNotBlank() && it.length <= 128 } &&
        value.assetIds.size <= value.attachmentUris.size &&
        value.assetIds.distinct().size == value.assetIds.size &&
        value.assetIds.all { it.isNotBlank() && it.length <= 256 }

internal fun MutableMap<String, PendingWrite>.removeMatchingPendingWrites(
    matches: (PendingWrite) -> Boolean,
): List<PendingWrite> {
    val removed = values.filter(matches)
    removed.forEach { remove(it.id) }
    return removed
}

internal fun decodePendingWrites(encoded: String): Map<String, PendingWrite> = runCatching {
    require(encoded.toByteArray(Charsets.UTF_8).size <= MaximumPendingWriteBytes)
    val array = JSONArray(encoded)
    require(array.length() <= MaximumPendingWrites)
    buildMap {
        repeat(array.length()) {
            val item = array.getJSONObject(it)
            val write = PendingWrite(
                communityOrigin = item.getString("community_origin"),
                accountId = item.getString("account_id"),
                kind = PendingWriteKind.valueOf(item.getString("kind")),
                ownerId = item.getString("owner_id"),
                id = item.getString("id"),
                body = item.getString("body"),
                authorMemberId = item.getString("author_member_id"),
                parentId = item.optionalString("parent_id"),
                attachmentUris = item.strings("attachment_uris"),
                attachmentUploadKeys = item.strings("attachment_upload_keys"),
                assetIds = item.strings("asset_ids"),
                sipRecipient = item.optionalString("sip_recipient"),
                sipMessageId = item.optionalString("sip_message_id"),
                chatOwnerAccountId = item.optionalStrictString("chat_owner_account_id"),
            )
            require(validPendingWrite(write) && write.id !in this)
            put(write.id, write)
        }
    }
}.getOrDefault(emptyMap())

internal fun encodePendingWrites(writes: Collection<PendingWrite>): String {
    require(writes.size <= MaximumPendingWrites)
    require(writes.all(::validPendingWrite))
    require(writes.map(PendingWrite::id).distinct().size == writes.size)
    val encoded = JSONArray(writes.map { write ->
        JSONObject()
            .put("community_origin", write.communityOrigin)
            .put("account_id", write.accountId)
            .put("kind", write.kind.name)
            .put("owner_id", write.ownerId)
            .put("id", write.id)
            .put("body", write.body)
            .put("author_member_id", write.authorMemberId)
            .put("parent_id", write.parentId)
            .put("attachment_uris", JSONArray(write.attachmentUris))
            .put("attachment_upload_keys", JSONArray(write.attachmentUploadKeys))
            .put("asset_ids", JSONArray(write.assetIds))
            .put("sip_recipient", write.sipRecipient)
            .put("sip_message_id", write.sipMessageId)
            .put("chat_owner_account_id", write.chatOwnerAccountId)
    }).toString()
    require(encoded.toByteArray(Charsets.UTF_8).size <= MaximumPendingWriteBytes)
    return encoded
}

class BasstokViewModel @JvmOverloads constructor(application: Application,
    appAttestation: NativeAppAttestation = PlayAppAttestation(application)) : AndroidViewModel(application) {
    private val nativeAppAdmission = NativeAppAdmission(viewModelScope, appAttestation)
    private val phoneCodeAuthority = AndroidPhoneCodeAuthority(appAttestation)
    internal val personalPhoneEntry = PersonalPhoneEntryDraft()
    private class UnsafePendingAssetCleanupException : Exception()

    private data class PendingAssetCleanupResult(
        val releasableUris: List<String>,
        val succeeded: Boolean,
    )

    private data class InitialRestore(
        val session: OriginSession?,
        val state: AppState,
        val quarantinedSnapshot: String?,
        val quarantinedMemberId: String?,
        val retryStateQuarantined: Boolean,
        val stagedAttachments: List<StagedAttachment>?,
    )

    private lateinit var settings: ClientSettings
    private lateinit var snapshot: android.content.SharedPreferences
    private val _state = MutableStateFlow(AppState(busy = true))
    val state: StateFlow<AppState> = _state.asStateFlow()
    private val _secureChat = MutableStateFlow<XmppChatSelection?>(null)
    internal val secureChat = _secureChat.asStateFlow()
    private val _secureRoom = MutableStateFlow<XmppRoomSelection?>(null)
    internal val secureRoom = _secureRoom.asStateFlow()
    private var encryptedGroupOwner: Pair<PresentationAuthorityFence, MemberIdentity>? = null
    internal var secureChatConnect: (XmppAccountEndpoint, CharArray) -> XmppStream = { endpoint, password ->
        XmppStream.connect(endpoint, password)
    }
    internal var secureChatAcceptance: suspend BasstokApi.(String, String, XmppEncrypted) -> XmppAccepted? =
        BasstokApi::xmppAccepted
    internal var secureChatPeerBundle: (XmppWire, String, UInt) -> XmppRemoteBundle? = XmppWire::bundle
    internal var secureChatRevokeDisplacedLogin: suspend BasstokApi.(String) -> Unit = BasstokApi::revokeXmppAppPassword
    internal var secureHistoryReadSegment: suspend BasstokApi.(String) -> XmppHistorySegment = BasstokApi::xmppHistorySegment
    internal var secureHistoryAppendSegment:
        suspend BasstokApi.(ULong, XmppHistoryPosition, ByteArray, XmppLocalLogin) -> XmppHistorySelection =
        BasstokApi::appendXmppHistory
    internal var secureHistoryMaintain:
        suspend BasstokApi.(XmppHistoryLifecycle, ULong, String?, XmppLocalLogin) -> XmppHistorySelection =
        BasstokApi::maintainXmppHistory
    internal var secureHistoryProvider: (android.content.Context, String, XmppHistoryOwner) -> XmppHistoryKeyProvider =
        ::XmppHistoryBlockStore
    private val automaticMessagesBackups = mutableMapOf<PresentationAuthorityFence, Boolean>()

    private fun closeSecureChat() {
        _secureChat.value?.chat?.close()
        _secureChat.value = null
        _secureRoom.value?.chat?.close()
        _secureRoom.value = null
    }
    private val _initialAccess = MutableStateFlow(InitialAccessState.Restoring)
    internal val initialAccess = _initialAccess.asStateFlow()
    private val _recentBasstoks = MutableStateFlow<List<String>>(emptyList())
    internal val recentBasstoks: StateFlow<List<String>> = _recentBasstoks.asStateFlow()
    private val _sessionEpoch = MutableStateFlow(0L)
    internal val sessionEpoch: StateFlow<Long> = _sessionEpoch.asStateFlow()
    private val _callLaunch = MutableStateFlow<AndroidCallLaunch?>(null)
    internal val callLaunch: StateFlow<AndroidCallLaunch?> = _callLaunch.asStateFlow()
    internal val phoneRuntime by lazy { PhoneRuntime.get(getApplication<Application>()) }
    internal val foregroundPhoneCalls get() = phoneRuntime.calls
    private val callSignals = MutableStateFlow(0L)
    private val phoneHistorySignals = MutableStateFlow(0L)
    internal val phoneHistoryRevision = phoneHistorySignals.asStateFlow()
    private var api: BasstokApi? = null
    @Volatile private var activeSession: OriginSession? = null
    private val outbox = linkedMapOf<String, PendingWrite>()
    private val delivering = mutableSetOf<String>()
    private val stagedAttachments = linkedMapOf<String, StagedAttachment>()
    private val activeAttachmentScopes = mutableSetOf<StagedAttachmentScope>()
    private val stagedAttachmentOperationFence = StagedAttachmentOperationFence()
    private val attachmentOwnershipMutex = Mutex()
    private val latestConnectAttemptFence = LatestConnectAttemptFence()
    private val pendingChatCreates = PendingChatCreateOwner(
        write = { encoded -> writePendingChatCreates(encoded) },
        discardPersistedState = { discardPersistedPendingChatCreates() },
        onUnrecoverablePersistence = {
            invalidateSessionForUnsafeRetryPersistence()
        },
    )
    private var foreground = true
    private var memberEvents: Job? = null
    private var detailEvents: Job? = null
    private var detailLoad: Job? = null
    private var detailLoadTarget: Destination? = null
    private val detailLoadFence = DetailLoadFence()
    private var outboxFlush: Job? = null
    private var pendingChatCreateFlush: Job? = null
    private var typingExpiry: Job? = null
    private var typingPulse: Job? = null
    private val typingPulseThrottle = ChatTypingPulseThrottle()
    // Keep only the last complete point result so an already-viewed Content
    // can be reopened from a notification while offline. Collection state
    // remains the bounded ContentSummary contract.
    private var retainedContent: Content? = null
    private val snapshotGeneration = AtomicLong()
    private val snapshotWriteFence = SnapshotWriteFence()
    private val outboxSnapshotGeneration = AtomicLong()
    private val outboxWriteFence = SnapshotWriteFence()
    // A session transition, definitive 403/404, or revocation event
    // invalidates every older authorization-scoped operation before it can
    // republish purged presentation.
    // ViewModel state and these reads are confined to the main dispatcher.
    private var presentationGeneration = 0L
    private var pushNavigationGeneration = 0L
    private var notificationConnectAttempt: Long? = null
    private val _activityPushReady = MutableStateFlow(false)
    internal val activityPushReady = _activityPushReady.asStateFlow()
    private var sessionAuthorizationGeneration = 0L
    private var quarantinedSnapshotJson: String? = null
    private var quarantinedSnapshotMemberId: String? = null
    private var participantSearchAuthorizationRevision = 0L
    private var participantSearchContext = ParticipantSearchContext(
        communityOrigin = "",
        accountId = null,
        memberId = null,
        authorizationRevision = participantSearchAuthorizationRevision,
    )
    private val participantSearchController = ParticipantSearchController(
        scope = viewModelScope,
        initialContext = participantSearchContext,
        request = { context, query, offset, limit ->
            check(context == participantSearchContext) {
                localized("Member search authorization context changed.")
            }
            check(
                context.communityOrigin.isNotBlank() &&
                    context.accountId != null && context.memberId != null,
            ) { localized("Member search requires an authenticated Account context.") }
            requireApi().searchMembers(query, offset, limit)
        },
        directRequest = { context, input ->
            check(context == participantSearchContext)
            val owner = requireNotNull(communicationOwner())
            check(owner.accountId == context.accountId && owner.memberId == context.memberId)
            communication(owner) { findDirectRecipient(owner, input) }
        },
        failureMessage = ::userMessage,
    )
    internal val participantSearch: StateFlow<ParticipantSearchState> =
        participantSearchController.state
    private val _cloudflareReturn = MutableStateFlow<CloudflareReturn?>(null)
    internal val cloudflareReturn = _cloudflareReturn.asStateFlow()
    private val _founderActivationRequested = MutableStateFlow(false)
    internal val founderActivationRequested = _founderActivationRequested.asStateFlow()
    private var founderActivation: kotlinx.coroutines.CompletableDeferred<Unit>? = null
    private var pendingPasskey: PendingPasskey? = null
    private val passkeyOperation = kotlinx.coroutines.sync.Mutex()
    private var pendingJoin: PendingSessionJoin? = null
    private var pendingAccountCreation: PendingAccountCreation? = null
    internal val pendingCreationHostname: String? get() = pendingAccountCreation?.hostname
    private val sessionEntryOperation = kotlinx.coroutines.sync.Mutex()
    private var pendingEmailSignIn: PendingEmailSignIn? = null
    private var custodyEmailSignIn: CustodyEmailSignIn? = null

    init {
        viewModelScope.launch {
            val initial = withContext(Dispatchers.IO) {
                settings = ClientSettings(application)
                _recentBasstoks.value = settings.recentBasstoks()
                snapshot = application.getSharedPreferences("basstok-disposable-home", 0)
                // A process death can interrupt recording finalization after
                // the app-private quarantine file exists but before its
                // controller can delete it. Such files are cleanup-only and
                // are never admitted as retryable uploads by a new process.
                sweepQuarantinedCallRecordings(application.filesDir)
                val retryStateQuarantined = settings.unsafeRetryStateQuarantined()
                val session = settings.session()
                outbox.putAll(restoreOutbox())
                pendingChatCreates.restore(restorePendingChatCreates())
                val stagedAttachments = restoreStagedAttachments()
                val serverUrl = settings.serverUrl.orEmpty()
                val encoded = snapshot.getString("value", null)
                val storedMemberId = encoded?.let(::disposableSnapshotMemberId)
                InitialRestore(
                    session = session,
                    state = if (encoded == null) {
                        AppState(serverUrl = serverUrl)
                    } else {
                        // A same-origin server may now resolve to a different
                        // Account. Do not publish any saved presentation
                        // until context and, where needed, Member identity are
                        // verified by the current connection.
                        AppState(serverUrl = serverUrl, offline = true)
                    },
                    quarantinedSnapshot = encoded,
                    quarantinedMemberId = storedMemberId,
                    retryStateQuarantined = retryStateQuarantined,
                    stagedAttachments = stagedAttachments,
                )
            }
            val restoredSession = initial.session
            val restored = initial.state
            quarantinedSnapshotJson = initial.quarantinedSnapshot
            quarantinedSnapshotMemberId = initial.quarantinedMemberId
            stagedAttachments.putAll(
                initial.stagedAttachments.orEmpty().associateBy { it.id },
            )
            if (initial.stagedAttachments == null) {
                // Invalid/legacy bytes grant no ownership. Replace them with
                // the one current empty registry before repairing ambient
                // persisted grants; never infer a compatibility owner.
                try {
                    persistStagedAttachments(emptyList())
                } catch (_: Exception) {
                    invalidateSessionForUnsafeRetryPersistence()
                    return@launch
                }
            }
            if (stagedAttachments.isNotEmpty()) {
                // Composer state is intentionally not durable. Registry bytes
                // exist only so an interrupted process can release every URI
                // grant and owned capture file on its next launch.
                withContext(NonCancellable) {
                    discardStagedAttachments { true }
                }
            }
            val durableAttachmentUris =
                outbox.values.flatMap(PendingWrite::attachmentUris) +
                    stagedAttachments.values.map(StagedAttachment::uri)
            if (!releaseUnownedPersistedReadGrants(durableAttachmentUris)) {
                invalidateSessionForUnsafeRetryPersistence()
                return@launch
            }
            val ownedPendingAssetNames = (
                durableAttachmentUris
                ).asSequence()
                .map(Uri::parse)
                .filter { it.authority == "${application.packageName}.files" }
                .mapNotNull(Uri::getLastPathSegment)
                .toSet()
            withContext(Dispatchers.IO) {
                sweepQuarantinedPendingAssets(
                    application.filesDir,
                    ownedPendingAssetNames,
                )
            }
            if (initial.retryStateQuarantined ||
                restoredSession == null &&
                (outbox.isNotEmpty() || pendingChatCreates.values().isNotEmpty())) {
                purgeAllPendingMutations()
            }
            retainedContent = restored.selectedContent
            commitActiveSession(restoredSession, restored)
            _state.value = restored
            if (restored.serverUrl.isNotBlank()) connect(restored.serverUrl, silent = true).join()
        }.invokeOnCompletion { _activityPushReady.value = true }
    }

    internal fun startUsingBasstok(openingLink: Boolean = false) = viewModelScope.launch {
        if (_initialAccess.value !in listOf(InitialAccessState.Restoring, InitialAccessState.Unavailable)) return@launch
        val retrying = _initialAccess.value == InitialAccessState.Unavailable
        _initialAccess.value = InitialAccessState.Opening
        _activityPushReady.first { it }
        val saved = activeSession
        if (saved != null && retrying && !openingLink) connect(_state.value.serverUrl).join()
        _initialAccess.value = if (!openingLink && activeSession != null &&
            !_state.value.signedIn && !_state.value.phoneVerificationRequired) {
            InitialAccessState.Unavailable
        } else {
            InitialAccessState.Ready
        }
    }

    internal suspend fun requestPersonalPhoneCode(number: String): PhoneRecoveryProof {
        check(_initialAccess.value == InitialAccessState.Ready && activeSession == null)
        val fence = presentationAuthorityFence()
        val host = BasstokApi(BasstokHostingOrigin)
        val request = PhoneCodeRequest(PhoneCodeOperation.Recover, BasstokHostingOrigin, number,
            newSessionToken(), voiceCallerIdConsent = true)
        fun current() = activeSession == null && fence.accepts(presentationGeneration, sessionAuthorizationGeneration)
        return phoneCodeAuthority.withProof(request, ::current, host::androidPhoneChallenge) { proof ->
            host.requestPhoneRecovery(request, proof).also { if (!current()) throw CancellationException() }
        }
    }

    internal suspend fun verifyPersonalPhoneCode(proof: PhoneRecoveryProof, code: String): PhoneRecoveryAccount? {
        check(activeSession == null)
        val fence = presentationAuthorityFence()
        val matches = BasstokApi(BasstokHostingOrigin).verifyPhoneRecovery(proof, code)
        val recent = _recentBasstoks.value
        val saved = withContext(Dispatchers.IO) {
            val qualified = matches.associateBy { it.origin }
            recent.mapNotNull(qualified::get)
                .filter { settings.session(it.origin, it.id) != null }
                .associate { it.origin to it.id }
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
        return preferredPhoneRecoveryAccount(matches, saved)
    }

    internal fun finishPersonalPhoneEntry(proof: PhoneRecoveryProof, account: PhoneRecoveryAccount?) =
        completeVerifiedPersonalPhoneEntry(account?.id) {
            val host = BasstokApi(BasstokHostingOrigin)
            if (account == null) host.createPhoneAccount(proof)
            else {
                // Recovery consumes the proof. On a lost response, check the exact
                // target and known completion token before another explicit attempt.
                val target = BasstokApi(account.origin)
                check(target.context() == account.id) { localized("Unexpected account address.") }
                val credential = OriginSession(account.origin, proof.completion)
                val replay = BasstokApi(account.origin, admittedSession = credential)
                try {
                    replay.sessionState()
                    credential
                } catch (failure: ApiFailure) {
                    if (failure.status != 401) throw failure
                    host.recoverPhoneSession(proof, account)
                }
            }
        }

    // The hosting response supplies only a candidate session. Use the ordinary
    // admission path to confirm current phone control, Account identity and Terms.
    internal fun completeVerifiedPersonalPhoneEntry(matchedAccountId: String?, admit: suspend () -> OriginSession) =
        completeSignIn(done = {}, expectedAccountId = matchedAccountId, requirePhoneControl = true,
            newPersonalPhoneAccount = matchedAccountId == null) {
            check(activeSession == null)
            admit()
        }

    internal fun openAccountChooser() = viewModelScope.launch {
        if (_initialAccess.value == InitialAccessState.Opening) return@launch
        // Browsing other Accounts must not revoke saved access after a failed restore.
        _initialAccess.value = InitialAccessState.Ready
    }

    fun connect(input: String, silent: Boolean = false, joinWhenUnsigned: Boolean = false,
        notificationNavigation: Long? = null, onConnected: (Boolean) -> Unit = {}): Job =
        connectAccount(input, silent, joinWhenUnsigned, notificationNavigation, onConnected = onConnected)

    private fun connectAccount(input: String, silent: Boolean = false, joinWhenUnsigned: Boolean = false,
        notificationNavigation: Long? = null, custodyReview: CustodyReview? = null,
        onConnected: (Boolean) -> Unit = {}): Job {
        cancelCustodyEmailSignIn()
        if (notificationNavigation == null) advancePushNavigation()
        val connectAttempt = latestConnectAttemptFence.begin()
        notificationConnectAttempt = connectAttempt.takeIf { notificationNavigation != null }
        return launch(
            refresh = if (silent) false else true,
            stillCurrent = { latestConnectAttemptFence.accepts(connectAttempt) },
        ) {
        participantSearchController.reset()
        val origin = BasstokEndpoint.normalizeBaseUrl(input.trim().removeSuffix("/account"), BuildConfig.DEBUG)
        val connectionFence = presentationAuthorityFence()
        val authoritySession = activeSession
        val destination = custodyReview?.destination
        fun acceptsConnectionAuthority(): Boolean =
            latestConnectAttemptFence.accepts(connectAttempt) &&
                (notificationNavigation == null || notificationNavigation == pushNavigationGeneration) &&
                connectionFence.accepts(
                presentationGeneration,
                sessionAuthorizationGeneration,
            ) && activeSession == authoritySession
        custodyReview?.requireCurrent()
        if (!acceptsConnectionAuthority()) return@launch
        val accountId = BasstokApi(origin).context()
        if (!acceptsConnectionAuthority()) return@launch
        val requestSession = withContext(Dispatchers.IO) { settings.session(origin, accountId) }
        if (!acceptsConnectionAuthority()) return@launch
        val client = BasstokApi(
            origin,
            admittedSession = requestSession,
            onUnauthorized = ::expireSessionIfCurrent,
        )
        if (!acceptsConnectionAuthority()) return@launch
        // A custody review can open only the session it showed before confirmation.
        if (destination != null && (destination.owner.accountId != accountId ||
                !client.sameNewsAuthority(destination.api))) throw CustodySessionChanged()
        val sessionState = if (requestSession != null) try {
            nativeAppAdmission.admit(client, requestSession, client.sessionState(), ::acceptsConnectionAuthority)
        } catch (failure: ApiFailure) {
            if (failure.status != 401 && !failure.isDefinitivePresentationClosure) throw failure
            null
        } else null
        if (!acceptsConnectionAuthority()) return@launch
        if (destination != null && (sessionState?.admitted != true ||
                sessionState.memberId != destination.owner.memberId)) throw CustodySessionChanged()
        val needsPhone = sessionState?.admitted == false
        var accountAccessRevoked = false
        val account = if (needsPhone) null else try {
            client.account(accountId)
        } catch (failure: ApiFailure) {
            if (!acceptsConnectionAuthority()) return@launch
            if (failure.status != 401 &&
                !failure.isDefinitivePresentationClosure) throw failure
            accountAccessRevoked = failure.isDefinitivePresentationClosure
            null
        }
        if (!acceptsConnectionAuthority()) return@launch
        val labels = if (account == null) emptyList() else client.labels().items
        if (!acceptsConnectionAuthority()) return@launch
        val member = sessionState?.memberId
        if (!acceptsConnectionAuthority()) return@launch
        val safety = member?.takeUnless { needsPhone }?.let { runCatching { client.accountSafety() }.getOrNull() }
        if (!acceptsConnectionAuthority()) return@launch
        if (destination != null && safety == null) throw CustodySessionChanged()
        check(client.context() == accountId) {
            localized("The community changed Accounts while connecting.")
        }
        if (!acceptsConnectionAuthority()) return@launch
        val retainedSession = requestSession.takeIf { member != null }
        val quarantined = quarantinedSnapshotJson
        val quarantinedAccountId = quarantined?.let(
            ::disposableSnapshotAccountId,
        )
        val snapshotPrincipalMatches = quarantinedSnapshotMemberId == null ||
            (quarantinedSnapshotMemberId == member && retainedSession != null)
        val verifiedQuarantined = quarantined?.takeIf {
            snapshotPrincipalMatches
        }?.let { encoded ->
            decodeDisposableSnapshot(
                encoded, origin, retainedSession,
                verifiedMemberId = member,
                expectedAccountId = accountId,
            )?.let { restored -> mergePendingSnapshot(restored, origin) }
        }
        val quarantinedIdentityMismatch =
            (quarantinedSnapshotMemberId != null &&
                quarantinedSnapshotMemberId != member) ||
                (quarantinedAccountId != null &&
                    quarantinedAccountId != accountId)
        if (quarantinedIdentityMismatch) {
            withContext(NonCancellable) { purgeAllPendingMutations() }
        }
        if (!acceptsConnectionAuthority()) return@launch
        custodyReview?.requireCurrent()
        val selected = withContext(Dispatchers.IO) {
            latestConnectAttemptFence.runIfCurrent(connectAttempt) {
                settings.selectServerIfSessionMatches(
                    origin,
                    expectedSession = authoritySession,
                    selectedSession = retainedSession,
                )
            } ?: false
        }
        if (!selected || !acceptsConnectionAuthority()) return@launch
        _recentBasstoks.value = withContext(Dispatchers.IO) { settings.rememberBasstok(origin) }
        if (!acceptsConnectionAuthority()) return@launch
        check(client.context() == accountId) {
            localized("The community changed Accounts while connecting.")
        }
        if (!acceptsConnectionAuthority()) return@launch
        val previous = verifiedQuarantined ?: _state.value
        val replacingCommunity = requiresPrivateStatePurgeBeforeCommunityAdmission(
            previousOrigin = previous.serverUrl,
            previousAccountId = previous.resolvedAccountId,
            nextOrigin = origin,
            nextAccountId = accountId,
            quarantinedAccountId = quarantinedAccountId,
        )
        val privateStateOwnerMismatch = hasIncompatiblePrivateStateOwner(
            pendingWrites = outbox.values,
            pendingChatCreates = pendingChatCreates.values(),
            stagedAttachments = stagedAttachments.values,
            resolvedOrigin = origin,
            resolvedAccountId = accountId,
            verifiedMemberId = member,
        )
        val mustPurgePrivateStateBeforeAdmission =
            replacingCommunity || privateStateOwnerMismatch
        val authenticationLost = authoritySession != null && member == null
        val memberIdentityChanged = previous.memberId != null &&
            member != null && previous.memberId != member
        // A completed reconnect can change session visibility even when the
        // origin is unchanged. Never admit a detail response begun against
        // the superseded connection state.
        invalidateDetailLoad()
        if (needsPhone || replacingCommunity || authenticationLost || memberIdentityChanged) {
            memberEvents?.cancel()
            detailEvents?.cancel()
            retainedContent = null
            leaveChatTypingScope()
        }
        if (mustPurgePrivateStateBeforeAdmission) {
            // Derive authority from every restored durable owner, not the
            // disposable presentation. Tenant-scoped retry bytes and grants
            // must be gone (or the old credential durably refused) before the
            // resolved Account becomes the resident authority context.
            withContext(NonCancellable) {
                val stagedRemoved = purgeAttachmentScopes { true }
                if (stagedRemoved) {
                    purgeAllPendingMutations()
                } else {
                    invalidateSessionForUnsafeRetryPersistence()
                }
            }
            if (!acceptsConnectionAuthority()) return@launch
            if (stagedAttachments.isNotEmpty() || outbox.isNotEmpty() ||
                pendingChatCreates.values().isNotEmpty()) {
                withContext(NonCancellable) {
                    invalidateSessionForUnsafeRetryPersistence()
                }
                return@launch
            }
        }
        val presented = when {
            needsPhone -> previous.withAccountPresentationRevoked()
            replacingCommunity -> AppState()
            authenticationLost || memberIdentityChanged ->
                previous.withAccountPresentationRevoked()
            else -> previous
        }
        val connected = presented.copy(
            phoneVerificationRequired = needsPhone,
            initialPersonalWelcome = false,
            serverUrl = origin, accountId = accountId,
            account = account, labels = labels, memberId = member,
            accountSafety = safety,
            accountSecurity = AccountSecurityState(),
            contentCapabilities = null,
            chats = if (member == null) emptyList() else presented.chats,
            memberConnections = emptyList(),
            memberConnectionsLoaded = false,
            connectionMutationMemberId = null,
            selectedChat = if (member == null) null else presented.selectedChat,
            messages = if (member == null) emptyList() else presented.messages,
            notifications = if (member == null) emptyList() else presented.notifications,
            busy = false, error = null,
        )
        if (!acceptsConnectionAuthority()) return@launch
        quarantinedSnapshotJson = null
        quarantinedSnapshotMemberId = null
        commitActiveSession(retainedSession, connected)
        _state.value = connected
        fun acceptsInstalledConnection(): Boolean =
            latestConnectAttemptFence.accepts(connectAttempt) &&
                activeSession == retainedSession &&
                _state.value.serverUrl == origin &&
                _state.value.resolvedAccountId == accountId
        withContext(NonCancellable) {
            purgeAttachmentScopes {
                it.sessionGeneration != sessionAuthorizationGeneration
            }
        }
        if (!acceptsInstalledConnection()) return@launch
        if (needsPhone) {
            saveSnapshot()
            onConnected(false)
            return@launch
        }
        if (accountAccessRevoked) {
            revokeAccountPresentation()
            return@launch
        }
        if (authenticationLost || memberIdentityChanged) {
            withContext(NonCancellable) {
                try {
                    purgeAllPendingMutations()
                } finally {
                    saveSnapshot()
                }
            }
            if (!acceptsInstalledConnection()) return@launch
        }
        if (!acceptsInstalledConnection()) return@launch
        kotlinx.coroutines.currentCoroutineContext().ensureActive()
        if (joinWhenUnsigned && !_state.value.signedIn) {
            val enrollment = join("", stillCurrent = ::acceptsInstalledConnection, done = {})
            try {
                enrollment.join()
            } finally {
                withContext(NonCancellable) { enrollment.cancelAndJoin() }
            }
            return@launch
        }
        notificationConnectAttempt = null
        onConnected(_state.value.signedIn)
        refreshHome()
        connected.selectedContent?.let {
            openContent(it.id, connected.highlightedCommentId)
        }
        flushOutbox()
        flushPendingChatCreates()
        restartEventObservation()
        }
    }

    fun disconnect(): Job {
        latestConnectAttemptFence.invalidate()
        return launch {
        val fence = presentationAuthorityFence()
        val disconnectedSession = activeSession
        participantSearchController.reset()
        invalidateDetailLoad()
        leaveChatTypingScope()
        if (_state.value.signedIn) requireApi().signOut()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            withContext(Dispatchers.IO) {
                disconnectedSession?.let { settings.clearSessionIfMatches(it.origin, it.token) }
            }
            return@launch
        }
        val disconnectedAttempt = commitUnauthenticatedPresentation(AppState())
        api = null
        withContext(NonCancellable) {
            try {
                purgeAttachmentScopes { true }
                purgeAllPendingMutations()
                withContext(Dispatchers.IO) {
                    disconnectedSession?.let { settings.clearSessionIfMatches(it.origin, it.token) }
                    latestConnectAttemptFence.runIfCurrent(disconnectedAttempt) { settings.serverUrl = null }
                }
                clearDisposableSnapshot()
            } catch (failure: Exception) {
                withContext(Dispatchers.IO) {
                    settings.quarantineSessionForUnsafeRetryState()
                }
                throw failure
            }
        }
        }
    }

    fun navigate(destination: Destination) {
        advancePushNavigation()
        if (destination != Destination.Messages) closeSecureChat()
        val retainsCurrentDetail =
            (destination == Destination.Home && _state.value.selectedContent != null) ||
                (destination == Destination.Messages && _state.value.selectedChat != null)
        if (!retainsCurrentDetail) invalidateDetailLoad()
        _state.value = _state.value.copy(
            destination = destination,
            selectedContent = if (destination == Destination.Home) _state.value.selectedContent else null,
            contentCapabilities = if (destination == Destination.Home)
                _state.value.contentCapabilities
            else null,
            selectedChat = if (destination == Destination.Messages) _state.value.selectedChat else null,
            highlightedCommentId = null,
            highlightedMessageId = null,
            error = null,
        )
        restartEventObservation()
        when (destination) {
            Destination.Home -> refreshHome()
            Destination.Messages, Destination.Calls, Destination.Contacts -> refreshChats()
            Destination.Activity -> refreshActivity()
            Destination.Search, Destination.Basstok, Destination.Communities, Destination.You, Destination.Email -> Unit
        }
    }

    fun back(): Boolean {
        advancePushNavigation()
        val value = _state.value
        return when {
            value.selectedContent != null ||
                detailLoadTarget == Destination.Home -> {
                invalidateDetailLoad()
                _state.value = value.copy(
                    selectedContent = null,
                    contentCapabilities = null,
                    comments = emptyList(),
                    highlightedCommentId = null,
                )
                restartEventObservation(); true
            }
            _secureChat.value != null || _secureRoom.value != null || value.selectedChat != null ||
                detailLoadTarget == Destination.Messages -> {
                closeSecureChat()
                invalidateDetailLoad()
                _state.value = value.copy(selectedChat = null, messages = emptyList(), highlightedMessageId = null)
                restartEventObservation(); true
            }
            value.destination != Destination.Messages -> { navigate(Destination.Messages); true }
            else -> false
        }
    }

    fun refresh() = if (_state.value.phoneVerificationRequired) Unit else when (_state.value.destination) {
        Destination.Home -> if (_state.value.selectedContent != null) openContent(_state.value.selectedContent!!.id) else refreshHome()
        Destination.Messages -> if (_state.value.selectedChat != null) openChat(_state.value.selectedChat!!.id, ownerAccountId = _state.value.selectedChat!!.ownerAccountId) else refreshChats()
        Destination.Calls, Destination.Contacts -> refreshChats()
        Destination.Activity -> refreshActivity()
        Destination.Search, Destination.Basstok, Destination.Communities, Destination.You, Destination.Email -> Unit
    }

    fun refreshHome(labelId: String? = null) = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val page = try {
            requireApi().contents(labelId)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            contents = page.items.filter(::isVisibleAuthor),
            selectedLabelId = labelId,
            contentNextOffset = page.nextOffset,
            offline = false,
        )
        saveSnapshot()
    }

    fun loadMoreContents() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val offset = _state.value.contentNextOffset ?: return@launch
        val page = try {
            requireApi().contents(_state.value.selectedLabelId, offset)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            contents = (_state.value.contents + page.items.filter(::isVisibleAuthor))
                .distinctBy(ContentSummary::id),
            contentNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }

    fun openContent(id: String, commentId: String? = null) {
        advancePushNavigation()
        closeSecureChat()
        val detailGeneration = beginDetailLoad(Destination.Home)
        val retainedCapabilities = _state.value.contentCapabilities.takeIf {
            _state.value.selectedContent?.id == id
        }
        val retained = _state.value.selectedContent?.takeIf { it.id == id }
            ?: retainedContent?.takeIf { it.id == id }
        _state.value = _state.value.enterContentDetail(
            retained,
            commentId,
            retainedCapabilities,
        )
        restartEventObservation()
        detailLoad = launchDetail(
            detailGeneration,
            onPresentationClosed = { revokeContentPresentation(id) },
        ) {
            val client = requireApi()
            val content = client.content(id)
            val capabilities = client.contentCapabilities(id)
            var page = client.comments(id)
            val newest = page.items.toMutableList()
            var deepLinkBatches = 0
            while (commentId != null && newest.none { it.id == commentId } &&
                page.nextOffset != null && deepLinkBatches++ < 9) {
                page = client.comments(id, requireNotNull(page.nextOffset))
                newest += page.items
            }
            if (commentId != null && newest.none { it.id == commentId }) {
                runCatching { client.comment(id, commentId) }
                    .getOrNull()?.let(newest::add)
            }
            val comments = mergePendingComments(
                id, newest.asReversed().filter(::isVisibleAuthor))
            val assets = hydrateAssets((content.assetIds + comments.flatMap(Comment::assetIds)).distinct())
            if (!detailLoadFence.accepts(detailGeneration)) return@launchDetail
            retainedContent = content
            _state.value = _state.value.copy(
                selectedContent = content,
                contentCapabilities = capabilities,
                comments = comments,
                commentNextOffset = page.nextOffset,
                assets = _state.value.assets + assets,
            )
            restartEventObservation()
            saveSnapshot()
        }
    }

    fun loadMoreComments() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val content = _state.value.selectedContent ?: return@launch
        val offset = _state.value.commentNextOffset ?: return@launch
        val page = try {
            requireApi().comments(content.id, offset)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeContentPresentation(content.id)
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
            _state.value.selectedContent?.id != content.id) return@launch
        _state.value = _state.value.copy(
            comments = mergePendingComments(
                content.id,
                (page.items.asReversed().filter(::isVisibleAuthor) +
                    _state.value.comments.filterNot { it.pending || it.failed })
                    .distinctBy(Comment::id),
            ),
            commentNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }

    internal fun publishContent(
        title: String,
        body: String,
        labelIds: List<String>,
        audience: SystemLabel?,
        attachmentScope: StagedAttachmentScope?,
        publicationId: String = UUID.randomUUID().toString(),
        done: () -> Unit,
    ) = launch {
        val fence = presentationAuthorityFence()
        if (attachmentScope != null && !acceptsAttachmentScope(attachmentScope)) return@launch
        val attachments = attachmentScope?.let { scope ->
            stagedAttachments.values.filter { it.scope == scope }
        }.orEmpty()
        val client = requireApi()
        val id = publicationId
        val resolver = getApplication<Application>().contentResolver
        val includesVisual = attachments.any { attachment ->
            resolver.getType(Uri.parse(attachment.uri))?.let {
                it.startsWith("image/") || it.startsWith("video/")
            } == true
        }
        client.beginContent(id, title.trim(), body.trim(), labelIds, audience = audience)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        val artwork = if (!includesVisual) {
            client.uploadContentAsset(id, id, "Channel.webp", "image/webp") {
                getApplication<Application>().resources.openRawResource(R.raw.news_channel_artwork)
            }
        } else null
        attachments.forEach { attachment ->
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
            upload(Uri.parse(attachment.uri), mapOf("content_id" to id), attachToParent = true,
                idempotencyKey = attachment.id)
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        val saved = client.finalizeContent(id)
        val capabilities = client.contentCapabilities(id)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            attachmentScope?.let { discardStagedAttachments { value -> value.scope == it } }
                ?: cleanupUnownedPendingAssetsOrQuarantine(
                    attachments.map(StagedAttachment::uri),
                )
            return@launch
        }
        val state = _state.value
        val openPublished = state.destination == Destination.Home && state.selectedContent == null
        if (openPublished) {
            invalidateDetailLoad()
            retainedContent = saved
        }
        _state.value = state.copy(
            contents = listOf(saved.summary()) + state.contents.filterNot { it.id == id },
            selectedContent = if (openPublished) saved else state.selectedContent,
            contentCapabilities = if (openPublished) capabilities else state.contentCapabilities,
            comments = if (openPublished) emptyList() else state.comments,
            commentNextOffset = if (openPublished) null else state.commentNextOffset,
            assets = artwork?.let { state.assets + (it.id to it) } ?: state.assets,
        )
        if (attachmentScope != null) {
            invalidateAttachmentScope(attachmentScope)
            discardStagedAttachments { it.scope == attachmentScope }
        } else {
            cleanupUnownedPendingAssetsOrQuarantine(
                attachments.map(StagedAttachment::uri),
            )
        }
        done()
    }

    fun replaceContentModeration(label: SystemLabel?) = launch {
        val fence = presentationAuthorityFence()
        val content = _state.value.selectedContent ?: return@launch
        val committed = try {
            requireApi().replaceContentModeration(content.id, label)
        } catch (failure: Exception) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) {
                return@launch
            }
            if (handleRejectedContentMutation(failure, content.id, fence)) {
                return@launch
            }
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        applyContentMutation(committed)
        saveSnapshot()
    }

    fun replaceContentAudience(label: SystemLabel?) = launch {
        val fence = presentationAuthorityFence()
        val content = _state.value.selectedContent ?: return@launch
        val committed = try {
            requireApi().replaceContentAudience(content.id, label)
        } catch (failure: Exception) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) {
                return@launch
            }
            if (handleRejectedContentMutation(failure, content.id, fence)) {
                return@launch
            }
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        applyContentMutation(committed)
        saveSnapshot()
    }

    fun setContentRepliesPaused(paused: Boolean) = launch {
        val fence = presentationAuthorityFence()
        val content = _state.value.selectedContent ?: return@launch
        val committed = try {
            requireApi().setContentRepliesPaused(content.id, paused)
        } catch (failure: Exception) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) {
                return@launch
            }
            if (handleRejectedContentMutation(failure, content.id, fence)) {
                return@launch
            }
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        applyContentMutation(committed)
        saveSnapshot()
    }

    fun setContentFeatured(featured: Boolean) = launch {
        val fence = presentationAuthorityFence()
        val content = _state.value.selectedContent ?: return@launch
        val committed = try {
            requireApi().setContentFeatured(content.id, featured)
        } catch (failure: Exception) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) {
                return@launch
            }
            if (handleRejectedContentMutation(failure, content.id, fence)) {
                return@launch
            }
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        applyContentMutation(committed)
        saveSnapshot()
    }

    fun replaceCommentModeration(commentId: String, label: SystemLabel?) = launch {
        val fence = presentationAuthorityFence()
        val content = _state.value.selectedContent ?: return@launch
        val committed = try {
            requireApi().replaceCommentModeration(
                content.id, commentId, label,
            )
        } catch (failure: Exception) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) {
                return@launch
            }
            if (handleRejectedContentMutation(failure, content.id, fence)) {
                return@launch
            }
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            comments = _state.value.comments.map {
                if (it.id == committed.id) committed else it
            },
        )
        saveSnapshot()
    }

    internal fun reply(
        body: String,
        parentId: String?,
        attachmentScope: StagedAttachmentScope?,
    ) {
        if (_state.value.contentReplyAvailability() !=
            ContentReplyAvailability.Available) {
            _state.value = _state.value.copy(error = localized("Replies are unavailable."))
            return
        }
        val content = _state.value.selectedContent ?: return
        val memberId = _state.value.memberId ?: return
        val fence = presentationAuthorityFence()
        if (attachmentScope != null && !acceptsAttachmentScope(attachmentScope)) return
        val attachments = attachmentScope?.let { scope ->
            stagedAttachments.values.filter { it.scope == scope }
        }.orEmpty()
        val id = UUID.randomUUID().toString()
        val pending = PendingWrite(
            communityOrigin = _state.value.serverUrl,
            accountId = requireNotNull(_state.value.resolvedAccountId),
            kind = PendingWriteKind.Comment,
            ownerId = content.id,
            id = id,
            body = body.trim(),
            authorMemberId = memberId,
            parentId = parentId,
            attachmentUris = attachments.map(StagedAttachment::uri),
            attachmentUploadKeys = attachments.map(StagedAttachment::id),
        )
        viewModelScope.launch { enqueueAndDeliver(pending, fence, attachmentScope) }
    }

    fun refreshChats() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val page = try {
            requireApi().chats()
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        val chats = page.items.sortedByDescending { it.latestMessage?.createdAt ?: it.createdAt.orEmpty() }
        _state.value = _state.value.copy(
            chats = chats,
            chatNextOffset = page.nextOffset,
            offline = false,
        )
        saveSnapshot()
    }

    fun loadMoreChats() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val offset = _state.value.chatNextOffset ?: return@launch
        val page = try {
            requireApi().chats(offset)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            chats = (_state.value.chats + page.items)
                .distinctBy { it.ownerAccountId to it.id }
                .sortedByDescending { it.latestMessage?.createdAt ?: it.createdAt.orEmpty() },
            chatNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }

    fun openChat(id: String, messageId: String? = null, ownerAccountId: String? = null,
        done: ((Chat) -> Unit)? = null) {
        val owner = communicationOwner() ?: return
        closeSecureChat()
        val account = ownerAccountId ?: owner.accountId
        advancePushNavigation()
        val detailGeneration = beginDetailLoad(Destination.Messages)
        val residentChat = _state.value.chats.find { it.id == id && it.ownerAccountId == account }
        _state.value = _state.value.enterChatDetail(residentChat, messageId)
        restartEventObservation()
        detailLoad = launchDetail(
            detailGeneration,
            onPresentationClosed = { revokeChatPresentation(id, account) },
        ) {
            val client = requireApi()
            val chat = client.chat(id, account)
            require(owner in chat.participantIdentities)
            val localWrite = account == owner.accountId && !chat.hasForeignMembers() && !chat.importedHistory
            var page = client.messages(id, ownerAccountId = account)
            val newest = page.items.toMutableList()
            var deepLinkBatches = 0
            while (messageId != null && newest.none { it.id == messageId } &&
                page.nextOffset != null && deepLinkBatches++ < 9) {
                page = client.messages(id, requireNotNull(page.nextOffset), account)
                newest += page.items
            }
            if (messageId != null && newest.none { it.id == messageId }) {
                runCatching { client.message(id, messageId, account) }
                    .getOrNull()?.let(newest::add)
            }
            val visible = newest.asReversed().filter {
                it.authorAccountId != null && it.authorAccountId != owner.accountId || isVisibleAuthor(it)
            }
            val messages = mergePendingMessages(ChatLocator(account, id), visible)
            val assets = if (localWrite) hydrateAssets((chat.assetIds + messages.flatMap(Message::assetIds)).distinct()) else emptyMap()
            if (!detailLoadFence.accepts(detailGeneration)) return@launchDetail
            _state.value = _state.value.copy(
                selectedChat = chat,
                messages = messages,
                messageNextOffset = page.nextOffset,
                assets = _state.value.assets + assets,
            )
            // A notification or public deep link may target a Chat outside the
            // bounded resident list. Start the detail stream only after that
            // exact Chat has become the selected scope.
            if (residentChat == null) restartEventObservation()
            val connections = if (localWrite) loadChatMemberConnections(chat) else emptyList()
            if (!detailLoadFence.accepts(detailGeneration)) return@launchDetail
            _state.value = _state.value.copy(
                memberConnections = connections,
                memberConnectionsLoaded = true,
            )
            saveSnapshot()
            if (detailLoadFence.accepts(detailGeneration)) done?.invoke(chat)
        }
    }

    fun loadMoreMessages() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val chat = _state.value.selectedChat ?: return@launch
        val target = chat.locator(_state.value.resolvedAccountId) ?: return@launch
        val offset = _state.value.messageNextOffset ?: return@launch
        val page = try {
            requireApi().messages(target.chatId, offset, target.ownerAccountId)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeChatPresentation(target.chatId, target.ownerAccountId)
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
            !isSelectedChat(target)) return@launch
        val currentOwner = communicationOwner() ?: return@launch
        val visible = (page.items.asReversed().filter {
            it.authorAccountId != null && it.authorAccountId != currentOwner.accountId || isVisibleAuthor(it)
        } + _state.value.messages.filterNot { it.pending || it.failed }).distinctBy(Message::id)
        _state.value = _state.value.copy(
            messages = mergePendingMessages(target, visible),
            messageNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }

    internal fun sendMessage(
        target: ChatLocator, author: MemberIdentity, body: String, attachmentScope: StagedAttachmentScope?,
    ): Boolean {
        val state = _state.value
        val chat = state.selectedChat ?: return false
        if (communicationOwner() != author || !isSelectedChat(target) ||
            !chat.canComposeRestTextAs(author) || chat.isFormerPersonalGroupFor(author, encryptedGroupsSelected(author)) ||
            body.isBlank()) return false
        val fence = presentationAuthorityFence()
        val supportsStaging = target.ownerAccountId == author.accountId && !chat.hasForeignMembers()
        val scopedAttachments = if (supportsStaging) attachmentScope else null
        if (scopedAttachments != null && !acceptsAttachmentScope(scopedAttachments)) return false
        val attachments = scopedAttachments?.let { scope ->
            stagedAttachments.values.filter { it.scope == scope }
        }.orEmpty()
        val pendingTypingPulse = typingPulse
        typingPulse = null
        val pending = PendingWrite(
            communityOrigin = state.serverUrl,
            accountId = author.accountId,
            kind = PendingWriteKind.Message,
            ownerId = target.chatId,
            id = UUID.randomUUID().toString(),
            body = body.trim(),
            authorMemberId = author.memberId,
            attachmentUris = attachments.map(StagedAttachment::uri),
            attachmentUploadKeys = attachments.map(StagedAttachment::id),
            chatOwnerAccountId = target.ownerAccountId,
        )
        viewModelScope.launch {
            // A delayed presence hint must not overtake the Message.
            pendingTypingPulse?.cancelAndJoin()
            enqueueAndDeliver(pending, fence, scopedAttachments)
        }
        return true
    }

    internal fun chatComposerChanged(target: ChatLocator, author: MemberIdentity, text: String) {
        val chat = _state.value.selectedChat ?: return
        if (!foreground || api == null || communicationOwner() != author ||
            !isSelectedChat(target) || !chat.canComposeRestTextAs(author) ||
            chat.isFormerPersonalGroupFor(author, encryptedGroupsSelected(author))) return
        val shouldPulse = typingPulseThrottle.onTextChanged(target.chatId, text)
        if (!shouldPulse || typingPulse?.isActive == true) return
        typingPulse = viewModelScope.launch {
            try {
                communication(author) {
                    if (isSelectedChat(target)) signalChatTyping(target.chatId, target.ownerAccountId)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Typing is disposable and never delays a Message.
            }
        }
    }

    fun retryPendingWrite(id: String) {
        val pending = outbox[id] ?: outbox.values.firstOrNull { it.sipMessageId == id } ?: return
        if (pending.isRetiredPrivateText || !pending.belongsTo(
                _state.value.serverUrl,
                _state.value.resolvedAccountId,
                _state.value.memberId,
            ) ||
            pending.id in delivering) return
        val fence = presentationAuthorityFence()
        markPending(pending, failed = false)
        delivering += pending.id
        viewModelScope.launch { deliverPending(pending, fence) }
    }

    fun discardPendingWrite(id: String) {
        val pending = outbox[id] ?: outbox.values.firstOrNull { it.sipMessageId == id } ?: return
        val fence = presentationAuthorityFence()
        delivering -= pending.id
        removePendingWritePresentation(pending)
        viewModelScope.launch {
            purgePendingWrites { candidate -> candidate.id == pending.id }
            if (fence.accepts(
                    presentationGeneration,
                    sessionAuthorizationGeneration,
                )) {
                saveSnapshot()
            }
        }
    }

    fun beginParticipantSearch() {
        participantSearchController.updateContext(participantSearchContext)
        participantSearchController.reset()
    }
    fun updateParticipantSearch(query: String) =
        participantSearchController.updateQuery(query)
    fun loadMoreParticipantSearch() = participantSearchController.loadMore()
    fun retryParticipantSearch() = participantSearchController.retry()
    fun endParticipantSearch() = participantSearchController.reset()

    internal fun openDirectRecipient(match: DirectRecipientMatch, done: () -> Unit) {
        val owner = communicationOwner() ?: return
        val search = participantSearchController.state.value
        if (search.context != participantSearchContext || _state.value.destination != Destination.Messages ||
            search.directMatch != match || directRecipientInput(search.query) != match.input) return
        val ticket = participantSearchController.beginDirectOpen(match) ?: return
        val fence = presentationAuthorityFence()
        val navigation = pushNavigationGeneration
        fun current() = fence == presentationAuthorityFence() && owner == communicationOwner() &&
            navigation == pushNavigationGeneration && _state.value.destination == Destination.Messages &&
            participantSearchController.acceptsDirectOpen(ticket, match)
        viewModelScope.launch {
            try {
                if (!current()) return@launch
                val secure = communication(owner) {
                    val endpoint = xmppAccountEndpoint()?.takeIf { it.sentArchive && XmppStream.supported() }
                        ?: throw ApiFailure(403, "secure_chat_unavailable", false,
                            localized("Encrypted messaging is unavailable."))
                    val recipient = xmppRecipient(match.input)
                    if (recipient.owner != match.member ||
                        recipient.jid.substringAfter('@') != endpoint.host || recipient.jid == endpoint.jid)
                        throw ApiFailure(403, "direct_recipient_changed", false, localized("This recipient is unavailable."))
                    XmppChatSelection(match.displayName, fence, privateChat(this, owner, endpoint, recipient, match.input),
                        prepareHistory = historyPreparation(owner, endpoint))
                }
                if (!current()) return@launch
                showSecureChat(secure)
                done()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (current()) participantSearchController.rejectDirectOpen(ticket, match, failure)
            } finally {
                participantSearchController.finishDirectOpen(ticket, match)
            }
        }
    }

    private fun privateChat(client: BasstokApi, owner: MemberIdentity, endpoint: XmppAccountEndpoint,
                            recipient: XmppRecipient, input: DirectRecipientInput? = null) =
        XmppPrivateChat(secureMessagingInstallation(client, owner, endpoint),
            client, recipient, input, secureChatAcceptance, secureChatPeerBundle,
            historyChanged = { if (endpoint.readableHistoryRecovery) requestAutomaticMessagesBackup(owner) })

    private fun secureMessagingInstallation(client: BasstokApi, owner: MemberIdentity, endpoint: XmppAccountEndpoint):
            XmppInstallation {
        val session = activeSession
        val authorization = sessionAuthorizationGeneration
        return XmppInstallation(getApplication<Application>(), client, owner, endpoint, secureChatConnect,
            viewModelScope, {
                withContext(Dispatchers.Main.immediate) {
                    if (activeSession != session || sessionAuthorizationGeneration != authorization ||
                        api !== client || communicationOwner() != owner)
                        throw CancellationException()
                }
            }, secureChatRevokeDisplacedLogin, secureHistoryProvider)
    }

    internal suspend fun <T> withKnownMessagesHistory(owner: MemberIdentity,
                                                      action: suspend XmppKnownHistory.() -> T): T =
        communication(owner) {
            val endpoint = xmppAccountEndpoint()?.takeIf { it.readableHistoryRecovery }
                ?: throw XmppAccessUnavailable()
            val installation = secureMessagingInstallation(this, owner, endpoint)
            try {
                XmppKnownHistory(this, installation, secureHistoryReadSegment, secureHistoryAppendSegment,
                    secureHistoryMaintain).action()
            } finally { installation.close() }
        }

    private fun historyPreparation(owner: MemberIdentity, endpoint: XmppAccountEndpoint):
            (suspend () -> XmppHistoryOutcome?)? {
        if (!endpoint.readableHistoryRecovery) return null
        return {
            try {
                withKnownMessagesHistory(owner) { restoreAutomatically() }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // A delayed or unavailable recovery provider does not block the conversation.
                null
            }
        }
    }

    internal fun requestAutomaticMessagesBackup(owner: MemberIdentity) {
        viewModelScope.launch {
            if (owner != communicationOwner()) return@launch
            val fence = presentationAuthorityFence()
            if (automaticMessagesBackups.put(fence, true) != null) return@launch
            try {
                while (owner == communicationOwner() && fence == presentationAuthorityFence()) {
                    delay(1_000)
                    if (owner != communicationOwner() || fence != presentationAuthorityFence()) break
                    automaticMessagesBackups[fence] = false
                    val result = withKnownMessagesHistory(owner) { backupAutomatically() }
                    if (result != XmppHistoryOutcome.More && automaticMessagesBackups[fence] != true) break
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Durable text and any in-flight request will be revisited on the next foreground action.
            } finally {
                automaticMessagesBackups.remove(fence)
            }
        }
    }

    private fun showSecureChat(secure: XmppChatSelection) {
        closeSecureChat()
        advancePushNavigation()
        invalidateDetailLoad()
        _state.value = _state.value.enterChatDetail(null, null)
        _secureChat.value = secure
        restartEventObservation()
    }

    internal suspend fun prepareEncryptedInbox(owner: MemberIdentity): XmppAccountEndpoint? {
        if (!XmppStream.supported()) return null
        val fence = presentationAuthorityFence()
        val endpoint = communication(owner) {
            xmppAccountEndpoint()?.takeIf { it.archiveInbox && it.sentArchive && it.guardedDeviceEnrollment }
        }
        if (fence == presentationAuthorityFence() && owner == communicationOwner() && endpoint?.encryptedRooms == true)
            encryptedGroupOwner = fence to owner
        return endpoint
    }

    internal suspend fun prepareEncryptedRoom(owner: MemberIdentity): XmppAccountEndpoint? {
        if (!XmppStream.supported()) return null
        val fence = presentationAuthorityFence()
        val endpoint = communication(owner) { xmppAccountEndpoint()?.takeIf { it.encryptedRooms } }
        if (fence == presentationAuthorityFence() && owner == communicationOwner() && endpoint != null)
            encryptedGroupOwner = fence to owner
        return endpoint
    }

    internal fun encryptedGroupsSelected(owner: MemberIdentity?) =
        owner != null && encryptedGroupOwner == (presentationAuthorityFence() to owner)

    internal suspend fun createEncryptedRoom(endpoint: XmppAccountEndpoint, matches: List<DirectRecipientMatch>,
                                             title: String) {
        val owner = requireNotNull(communicationOwner())
        val fence = presentationAuthorityFence()
        val navigation = pushNavigationGeneration
        fun current() = fence == presentationAuthorityFence() && owner == communicationOwner() &&
            navigation == pushNavigationGeneration && _state.value.destination == Destination.Messages
        require(matches.size in 2 until MaximumXmppRoomMembers && matches.map { it.member }.toSet().size == matches.size &&
            matches.none { it.member.accountId == owner.accountId })
        val room = communication(owner) {
            if (xmppAccountEndpoint() != endpoint || !current()) throw XmppAccessUnavailable()
            for (match in matches) {
                val recipient = xmppRecipient(match.input)
                if (recipient.owner != match.member || recipient.jid.substringAfter('@') != endpoint.host ||
                    recipient.jid == endpoint.jid) throw XmppAccessUnavailable()
            }
            val installation = secureMessagingInstallation(this, owner, endpoint)
            try {
                installation.createRoom(title, matches.map { it.member }) {
                    withContext(Dispatchers.Main.immediate) {
                        if (!current()) throw CancellationException()
                    }
                }
            } finally {
                installation.close()
            }
        }
        if (!current()) throw CancellationException()
        openEncryptedRoom(owner, endpoint, room, matches.associate { it.member to it.displayName })
    }

    internal fun openEncryptedRoom(owner: MemberIdentity, endpoint: XmppAccountEndpoint, room: XmppRoom,
                                   names: Map<MemberIdentity, String> = emptyMap()) {
        if (owner != communicationOwner() || _state.value.destination != Destination.Messages ||
            !endpoint.encryptedRooms || !XmppStream.supported()) return
        closeSecureChat()
        advancePushNavigation()
        invalidateDetailLoad()
        _state.value = _state.value.enterChatDetail(null, null)
        val client = requireApi()
        val installation = secureMessagingInstallation(client, owner, endpoint)
        _secureRoom.value = XmppRoomSelection(room, owner, presentationAuthorityFence(),
            XmppRoomChat(client, installation, owner, room.locator), names)
        restartEventObservation()
    }

    internal suspend fun publishEncryptedInboxDevice(owner: MemberIdentity, endpoint: XmppAccountEndpoint) =
        communication(owner) {
            val install = secureMessagingInstallation(this, owner, endpoint)
            try { install.publish() } finally { install.close() }
            if (endpoint.readableHistoryRecovery) requestAutomaticMessagesBackup(owner)
        }

    internal fun openEncryptedInbox(owner: MemberIdentity, endpoint: XmppAccountEndpoint, row: XmppInboxEntry) {
        if (owner != communicationOwner() || _state.value.destination != Destination.Messages ||
            !endpoint.archiveInbox || !endpoint.sentArchive || !endpoint.guardedDeviceEnrollment || !XmppStream.supported() ||
            row.peer.accountId == owner.accountId || row.jid == endpoint.jid ||
            row.jid.substringAfter('@') != endpoint.host) return
        val title = row.displayName ?: localized("Encrypted conversation")
        val peer = XmppRecipient(row.jid, row.peer, title)
        val secure = privateChat(requireApi(), owner, endpoint, peer)
        showSecureChat(XmppChatSelection(title, presentationAuthorityFence(), secure, row.conversationId,
            historyPreparation(owner, endpoint)))
    }

    private fun commitParticipantSearchContext(state: AppState) =
        commitParticipantSearchContext(
            communityOrigin = state.serverUrl,
            accountId = state.resolvedAccountId,
            memberId = state.memberId,
        )

    private fun commitParticipantSearchContext(
        communityOrigin: String,
        accountId: String?,
        memberId: String?,
    ) {
        check(participantSearchAuthorizationRevision != Long.MAX_VALUE) {
            localized("Member search authorization revision is exhausted.")
        }
        ++participantSearchAuthorizationRevision
        participantSearchContext = ParticipantSearchContext(
            communityOrigin = communityOrigin,
            accountId = accountId,
            memberId = memberId,
            authorizationRevision = participantSearchAuthorizationRevision,
        )
        participantSearchController.updateContext(participantSearchContext)
    }

    private fun commitActiveSession(value: OriginSession?, state: AppState) {
        closeSecureChat()
        nativeAppAdmission.select(value)
        _cloudflareReturn.value = null
        pendingPasskey = null
        pendingJoin = null
        pendingEmailSignIn = null
        cancelCustodyEmailSignIn()
        founderActivation?.cancel()
        dismissCall()
        invalidateDetailLoad()
        detailEvents?.cancel()
        detailEvents = null
        presentationGeneration += 1
        sessionAuthorizationGeneration += 1
        _sessionEpoch.value = sessionAuthorizationGeneration
        commitParticipantSearchContext(state)
        activeSession = value
        installAuthorityClient(state.serverUrl, value)
        val admitted = value.takeUnless { state.phoneVerificationRequired }
        ActivityPushRuntime.installSession(getApplication<Application>(), admitted, state.resolvedAccountId, state.memberId)
        phoneRuntime.installSession(admitted, state.resolvedAccountId, state.memberId)
    }

    private fun commitActiveSession(
        value: OriginSession?,
        communityOrigin: String,
        accountId: String?,
        memberId: String?,
    ) {
        closeSecureChat()
        nativeAppAdmission.select(value)
        _cloudflareReturn.value = null
        pendingPasskey = null
        pendingJoin = null
        pendingEmailSignIn = null
        cancelCustodyEmailSignIn()
        founderActivation?.cancel()
        dismissCall()
        invalidateDetailLoad()
        detailEvents?.cancel()
        detailEvents = null
        presentationGeneration += 1
        sessionAuthorizationGeneration += 1
        _sessionEpoch.value = sessionAuthorizationGeneration
        commitParticipantSearchContext(communityOrigin, accountId, memberId)
        activeSession = value
        installAuthorityClient(communityOrigin, value)
        ActivityPushRuntime.installSession(getApplication<Application>(), value, accountId, memberId)
        phoneRuntime.installSession(value, accountId, memberId)
    }

    private fun installAuthorityClient(
        communityOrigin: String,
        session: OriginSession?,
    ) {
        api = communityOrigin.takeIf(String::isNotBlank)?.let { origin ->
            BasstokApi(
                origin,
                admittedSession = session,
                onUnauthorized = ::expireSessionIfCurrent,
            )
        }
    }

    private fun commitUnauthenticatedPresentation(state: AppState): Long {
        val connectAttempt = latestConnectAttemptFence.begin()
        activeAttachmentScopes.clear()
        stagedAttachmentOperationFence.clear()
        commitActiveSession(null, state)
        memberEvents?.cancel()
        detailEvents?.cancel()
        memberEvents = null
        detailEvents = null
        retainedContent = null
        leaveChatTypingScope()
        _state.value = state
        return connectAttempt
    }

    internal fun presentationAuthorityFence() = PresentationAuthorityFence(
        presentationGeneration = presentationGeneration,
        sessionGeneration = sessionAuthorizationGeneration,
    )

    internal fun initialPersonalWelcomeIsCurrent(fence: PresentationAuthorityFence): Boolean =
        fence == presentationAuthorityFence() && _state.value.initialPersonalWelcomeReady

    internal fun cancelInitialPersonalWelcome(fence: PresentationAuthorityFence = presentationAuthorityFence()) {
        if (fence == presentationAuthorityFence() && _state.value.initialPersonalWelcome)
            _state.value = _state.value.copy(initialPersonalWelcome = false)
    }

    internal fun communicationOwner(): MemberIdentity? {
        val current = _state.value
        if (!current.signedIn) return null
        val account = current.resolvedAccountId ?: return null
        val member = current.memberId ?: return null
        return MemberIdentity(account, member)
    }

    internal fun custodyScope(): CustodyScope? {
        val owner = communicationOwner() ?: return null
        val origin = httpsAuthenticationOrigin(_state.value.serverUrl) ?: return null
        if (activeSession?.origin != origin) return null
        return CustodyScope(owner, origin, presentationAuthorityFence())
    }

    internal fun savedCustodySessionChanges() = settings.savedSessionChanges()

    internal suspend fun custodyOutlet(scope: CustodyScope): CustodyAccount {
        if (custodyScope() != scope) throw CancellationException()
        val session = requireNotNull(activeSession)
        val client = requireApi()
        val account = client.account(scope.owner.accountId)
        return CustodyAccount(scope.owner, account.name, client) {
            val stored = withContext(Dispatchers.IO) { settings.session(scope.origin, scope.owner.accountId) }
            stored == session && activeSession == session && custodyScope() == scope
        }.also { it.verify() }
    }

    internal suspend fun custodyDestinations(outlet: CustodyAccount, receive: (CustodyAccount) -> Unit) {
        val saved = withContext(Dispatchers.IO) { settings.savedNewsSessions() }
        for ((id, session) in saved) {
            if (id == outlet.owner.accountId || session.origin == outlet.origin ||
                httpsAuthenticationOrigin(session.origin) != session.origin) continue
            outlet.requireCurrent()
            val candidate = try {
                val destination = BasstokApi(session.origin, session, ::expireSessionIfCurrent)
                val (member, name) = checkCustodyDestination(destination, id)
                savedCustodyDestination(session, member, name).also { it.requireCurrent() }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                continue
            }
            outlet.requireCurrent()
            receive(candidate)
        }
    }

    private suspend fun checkCustodyDestination(
        client: BasstokApi, accountId: String,
    ): Pair<MemberIdentity, String> {
        require(client.custodyContextAccount() == accountId)
        val principal = client.sessionState()
        check(principal.admitted) { localized("Sign in to your personal Account to continue.") }
        // The archive listing requires the current founder, even when it is empty.
        client.contributionArchives()
        val account = client.account(accountId)
        return MemberIdentity(accountId, principal.memberId) to account.name
    }

    private fun savedCustodyDestination(session: OriginSession, member: MemberIdentity, name: String): CustodyAccount =
        CustodyAccount(member, name, BasstokApi(session.origin, session, ::expireSessionIfCurrent)) {
            withContext(Dispatchers.IO) { settings.session(session.origin, member.accountId) } == session
        }

    internal suspend fun requestCustodyEmailSignIn(
        scope: CustodyScope, outlet: CustodyAccount, address: String, email: String,
    ): CustodyEmailSignIn {
        outlet.verify()
        val origin = BasstokEndpoint.normalizeBaseUrl(address, allowLocalHttp = false)
        require(origin != outlet.origin && httpsAuthenticationOrigin(origin) == origin)
        val client = BasstokApi(origin)
        val destination = client.custodyContextAccount()
        require(destination != scope.owner.accountId)
        val expected = withContext(Dispatchers.IO) {
            val saved = settings.session(origin)
            check(saved == settings.session(origin, destination))
            saved
        }
        outlet.requireCurrent()
        val sourceSession = activeSession?.takeIf { custodyScope() == scope } ?: throw CancellationException()
        val pending = PendingEmailSignIn(origin, newSessionToken(), scope.fence.sessionGeneration)
        cancelCustodyEmailSignIn()
        val attempt = CustodyEmailSignIn(scope, outlet, sourceSession, destination, expected,
            latestConnectAttemptFence.snapshot(), pending)
        custodyEmailSignIn = attempt
        try {
            client.requestEmailSignIn(email.trim(), pending.completion)
            outlet.requireCurrent()
            return attempt
        } catch (failure: Exception) {
            cancelCustodyEmailSignIn(attempt)
            throw failure
        }
    }

    internal suspend fun awaitCustodySignIn(attempt: CustodyEmailSignIn): CustodyAccount? = try {
        withTimeoutOrNull(attempt.email.activeWithinMillis()) { attempt.result.await() }
    } finally {
        cancelCustodyEmailSignIn(attempt)
    }

    internal fun cancelCustodyEmailSignIn(attempt: CustodyEmailSignIn? = custodyEmailSignIn) {
        if (attempt != null && custodyEmailSignIn === attempt) {
            custodyEmailSignIn = null
            attempt.result.cancel()
        }
    }

    internal fun handlesCustodyEmailSignIn(link: EmailSignInLink): Boolean =
        custodyEmailSignIn?.appliesTo(link, custodyScope()) == true

    internal fun custodyEmailSignInDenial(link: EmailSignInLink): String? =
        if (custodyEmailSignIn?.accepts(link, custodyScope()) == true) null
        else localized("Return to the copy to request a fresh sign-in link.")

    private suspend fun completeCustodyEmailSignIn(link: EmailSignInLink, attempt: CustodyEmailSignIn): Boolean {
        fun current() = custodyEmailSignIn === attempt && attempt.accepts(link, custodyScope()) &&
            latestConnectAttemptFence.accepts(attempt.connectionGeneration)
        if (!current()) throw CancellationException()
        attempt.outlet.verify()
        val unsigned = BasstokApi(link.origin)
        require(unsigned.custodyContextAccount() == attempt.destinationAccount)
        if (!current()) throw CancellationException()
        check(sessionEntryOperation.tryLock()) { localized("Finish the current sign-in first.") }
        val token = OriginSession(link.origin, attempt.email.completion)
        val client = BasstokApi(link.origin, token)
        var stored = false
        var accepted = false
        try {
            val issueFailure = try {
                check(unsigned.completeEmailSignIn(link.token, attempt.email.completion) == token)
                null
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                failure
            }
            if (!current()) throw CancellationException()
            val session = try { client.sessionState() } catch (failure: Exception) {
                if (failure is CancellationException) throw failure
                throw issueFailure ?: failure
            }
            val principal = nativeAppAdmission.admit(client, token, session, ::current)
            check(principal.admitted) { localized("Sign in to your personal Account to continue.") }
            val (member, name) = checkCustodyDestination(client, attempt.destinationAccount)
            require(member.memberId == principal.memberId)
            attempt.outlet.verify()
            if (!current()) throw CancellationException()
            stored = withContext(NonCancellable) {
                withContext(Dispatchers.IO) {
                    latestConnectAttemptFence.runIfCurrent(attempt.connectionGeneration) {
                        if (!attempt.result.isActive) false
                        else settings.saveBackgroundSessionIfCurrent(attempt.sourceSession, attempt.previousSession, token,
                            attempt.destinationAccount)
                    } == true
                }
            }
            if (!stored) throw CancellationException()
            attempt.outlet.requireCurrent()
            if (!current()) throw CancellationException()
            accepted = attempt.result.complete(savedCustodyDestination(token, member, name))
            return accepted
        } finally {
            try {
                if (!accepted) withContext(NonCancellable) {
                    try {
                        if (stored) withContext(Dispatchers.IO) {
                            settings.restoreBackgroundSession(attempt.previousSession, token, attempt.destinationAccount)
                        }
                    } finally {
                        runCatching { client.signOut() }
                    }
                }
            } finally {
                sessionEntryOperation.unlock()
            }
        }
    }

    internal suspend fun acceptCustodyEmailSignIn(link: EmailSignInLink): Boolean {
        val attempt = custodyEmailSignIn ?: return false
        if (!attempt.accepts(link, custodyScope())) return false
        return try {
            withTimeoutOrNull(attempt.email.activeWithinMillis()) {
                completeCustodyEmailSignIn(link, attempt)
            } ?: false
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            attempt.result.completeExceptionally(failure)
            false
        }
    }

    internal suspend fun custodyContribution(outlet: CustodyAccount, storyId: String, replyId: String?): CustodySource.Contribution {
        val story = outlet.api.content(storyId)
        require(story.id == storyId)
        val body = if (replyId == null) {
            require(story.author.memberId == outlet.owner.memberId)
            story.body
        } else {
            val reply = outlet.api.comment(storyId, replyId)
            require(reply.id == replyId && reply.author.memberId == outlet.owner.memberId)
            reply.body
        }
        val selection = withContext(Dispatchers.Default) {
            CustodySource.Contribution(storyId, replyId, story.title, contributionExcerpt(body), custodyBodyDigest(body))
        }
        outlet.requireCurrent()
        return selection
    }

    internal fun openCustodyChat(review: CustodyReview, id: String): Job {
        val destination = review.destination
        return connectAccount(destination.origin, custodyReview = review) { signedIn ->
            if (signedIn && communicationOwner() == destination.owner && requireApi().sameNewsAuthority(destination.api))
                openChat(id, ownerAccountId = destination.owner.accountId)
        }
    }

    internal suspend fun <T> communication(owner: MemberIdentity, perform: suspend BasstokApi.() -> T): T {
        val fence = presentationAuthorityFence()
        if (owner != communicationOwner()) throw CancellationException()
        val client = requireApi()
        val session = activeSession
        try {
            val result = client.perform()
            kotlinx.coroutines.currentCoroutineContext().ensureActive()
            if (fence != presentationAuthorityFence() || owner != communicationOwner()) throw CancellationException()
            return result
        } catch (failure: ApiFailure) {
            if (failure.status == 401 && session != null && fence == presentationAuthorityFence()) {
                expireSessionIfCurrent(session)
            }
            throw failure
        }
    }

    internal fun callerIdChoice(owner: MemberIdentity): CallerIdChoice {
        val session = activeSession
        return if (session != null && owner == communicationOwner())
            settings.callerIdChoice(session.origin, owner) else CallerIdChoice.Basstok
    }

    internal fun chooseCallerId(owner: MemberIdentity, choice: CallerIdChoice) {
        val session = requireNotNull(activeSession)
        check(owner == communicationOwner())
        settings.saveCallerIdChoice(session.origin, owner, choice)
    }

    internal suspend fun requestSponsoredCallerIdCode(owner: MemberIdentity, number: String): PendingPhone {
        val session = requireNotNull(activeSession)
        val fence = presentationAuthorityFence()
        fun current() = session == activeSession && owner == communicationOwner() &&
            fence == presentationAuthorityFence()
        return communication(owner) {
            val capability = requireNotNull(sponsoredCallerId())
            require(capability.personalNumber == number &&
                capability.personalStatus == PersonalCallerIdStatus.VerificationRequired)
            val input = PhoneCodeRequest(PhoneCodeOperation.VerifyMember, session.origin, number,
                session.token, voiceCallerIdConsent = true)
            val host = BasstokApi(BasstokHostingOrigin)
            phoneCodeAuthority.withProof(input, ::current, host::androidPhoneChallenge) { proof ->
                val response = requestSponsoredCallerId(input, proof)
                if (!current()) throw CancellationException()
                requireNotNull(response.pending)
            }
        }
    }

    internal suspend fun completeSponsoredCallerIdCode(owner: MemberIdentity, pending: PendingPhone,
                                                       code: String): SponsoredCallerId {
        return communication(owner) {
            val capability = requireNotNull(sponsoredCallerId())
            require(capability.personalNumber == pending.phoneNumber &&
                capability.personalStatus == PersonalCallerIdStatus.VerificationRequired)
            val response = completeSponsoredCallerId(pending.verificationId, code)
            require(response.verifiedPhone?.phoneNumber == pending.phoneNumber)
            requireNotNull(sponsoredCallerId()).also { require(it.personalNumber == pending.phoneNumber) }
        }
    }

    internal fun openChatFromInbox(entry: FiledChat) { openChat(entry.chat.id, ownerAccountId = entry.accountId) }
    internal fun backToMessages() { navigate(Destination.Messages) }

    internal suspend fun officialApps(): ManagedAppCatalog {
        val fence = presentationAuthorityFence()
        val catalog = requireApi().officialApps()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            throw CancellationException(localized("Account changed."))
        }
        return catalog
    }

    internal suspend fun managedAccount(): Account {
        val fence = presentationAuthorityFence()
        val value = requireApi().managedAccount()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun managedMembers(offset: Long = 0): Page<Member> {
        val fence = presentationAuthorityFence()
        requireApi().managedAccount()
        val value = requireApi().members(offset)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun communityEmail(): CommunityEmail {
        val fence = presentationAuthorityFence()
        val value = requireApi().communityEmail()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }


    internal suspend fun dnsState(): DnsState {
        val fence = presentationAuthorityFence()
        val value = requireApi().dnsState()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }
    internal suspend fun domainAvailability(domain: String): DomainAvailability {
        val fence = presentationAuthorityFence()
        val value = requireApi().domainAvailability(domain)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal fun cloudflareConnection(claim: DnsClaim): CloudflareConnection {
        val client = requireApi()
        val fence = presentationAuthorityFence()
        val accountId = requireNotNull(_state.value.resolvedAccountId)
        fun current() {
            if (api !== client || _state.value.resolvedAccountId != accountId ||
                !fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        }
        return CloudflareConnection(claim, accountId, ::current,
            authorize = { current(); requireFounderActivation(); current() },
            read = { client.cloudflareStatus(claim) }, begin = { client.beginCloudflare(claim) },
            complete = { client.completeCloudflare(claim, it) }, verify = { client.verifyCloudflare(claim) },
            disconnect = { client.disconnectCloudflare(claim) }, inspect = { client.inspectCloudflareDns(claim) },
            assign = { client.assignCloudflareDns(claim, it) }, release = { client.releaseCloudflareDns(claim, it) },
            update = { assignment, record -> client.updateCloudflareDns(claim, assignment, record) },
            reconcile = { client.reconcileCloudflareDns(claim, it) }, delete = { client.deleteCloudflareDns(claim, it) },
            create = { client.createCloudflareDns(claim, it) }, reconcileCreation = { client.reconcileCloudflareCreation(claim, it) },
            previewNative = { client.previewCloudflareNativeDns(claim) },
            prepareNative = { client.prepareCloudflareNativeDns(claim, it) })
    }
    internal suspend fun createDnsClaim(apex: String) = dnsMutation { this.createDnsClaim(apex) }
    internal suspend fun verifyDnsClaim(claim: DnsClaim) = dnsMutation { this.verifyDnsClaim(claim) }
    internal suspend fun cancelDnsClaim(claim: DnsClaim) = dnsMutation { this.cancelDnsClaim(claim) }
    internal suspend fun saveDns(draft: DnsDraft) = dnsMutation { this.saveDns(draft) }
    internal suspend fun publishDns(zone: DnsZone) = dnsMutation { this.publishDns(zone) }

    private suspend fun dnsMutation(operation: suspend BasstokApi.() -> Unit) {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        requireApi().operation()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
    }

    internal suspend fun checkCommunityEmail(input: CommunityEmailInput) {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        requireApi().checkCommunityEmail(input)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
    }

    internal suspend fun emailDnsClaims(): List<DnsClaim> {
        val fence = presentationAuthorityFence()
        val value = requireApi().dnsClaims()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun checkEmailDns(claim: DnsClaim, record: EmailDnsRecord): EmailDnsObservation {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        val value = requireApi().checkEmailDns(claim, record)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun saveCommunityEmail(input: CommunityEmailInput): CommunityEmail {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        val value = requireApi().saveCommunityEmail(input)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun accountStorage(): AccountStorage {
        val fence = presentationAuthorityFence()
        val value = requireApi().accountStorage()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun checkAccountStorage(input: CustomerStorageInput) {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        requireApi().checkAccountStorage(input)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
    }

    internal suspend fun activateAccountStorage(input: CustomerStorageInput): AccountStorage {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        val value = requireApi().activateAccountStorage(input)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun resumeAccountStorage(): AccountStorage {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        val value = requireApi().resumeAccountStorage()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun memberProfile(id: String): Member {
        val fence = presentationAuthorityFence()
        val value = requireApi().readMember(id)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun currentMemberProfile(): Member = memberProfile(requireNotNull(_state.value.memberId))


    internal suspend fun chatPhone(chatId: String, action: ChatPhoneAction): ChatPhone {
        check(_state.value.signedIn)
        val fence = presentationAuthorityFence()
        val session = activeSession
        val client = requireApi()
        try {
            val value = client.chatPhone(chatId, action)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            return value
        } catch (failure: Exception) {
            if (failure is CancellationException) throw failure
            handleRejectedChatMutation(failure, chatId, fence, session)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            throw failure
        }
    }

    internal suspend fun chatCalling(chatId: String, action: ChatCallingAction): ChatCalling {
        check(_state.value.signedIn)
        val fence = presentationAuthorityFence()
        val session = activeSession
        val client = requireApi()
        try {
            val value = client.chatCalling(chatId, action)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            return value
        } catch (failure: Exception) {
            if (failure is CancellationException) throw failure
            handleRejectedChatMutation(failure, chatId, fence, session)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            throw failure
        }
    }

    internal fun sendSipText(chatId: String, recipient: String, text: String): Boolean {
        val current = _state.value
        val member = current.memberId ?: return false
        val account = current.resolvedAccountId ?: return false
        if (!current.signedIn || current.selectedChat?.id != chatId ||
            current.selectedChat.participants.none { it.id == member } ||
            !validSipRecipient(recipient) || !validSipText(text)) return false
        val pending = PendingWrite(current.serverUrl, account, PendingWriteKind.SipMessage, chatId,
            UUID.randomUUID().toString(), text, member, sipRecipient = recipient)
        if (outbox.values.any { it.conflictsWithSipSubmission(pending) }) {
            _state.value = current.copy(error = localized("Send or discard an earlier failed item first."))
            return false
        }
        val fence = presentationAuthorityFence()
        viewModelScope.launch { enqueueAndDeliver(pending, fence) }
        return true
    }

    internal suspend fun sendSms(chatId: String, id: String, recipient: String, body: String): Message {
        check(_state.value.signedIn)
        val fence = presentationAuthorityFence()
        val session = activeSession
        try {
            val value = requireApi().sendSms(chatId, id, recipient, body)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            val current = _state.value
            if (current.selectedChat?.id == chatId && current.messages.none { it.id == value.id }) {
                _state.value = current.copy(messages = current.messages + value)
            }
            return value
        } catch (failure: Exception) {
            if (failure is CancellationException) throw failure
            handleRejectedChatMutation(failure, chatId, fence, session)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            throw failure
        }
    }

    internal suspend fun sendFax(chatId: String, id: String, input: FaxSendInput): Message {
        check(_state.value.signedIn)
        val fence = presentationAuthorityFence()
        val session = activeSession
        val memberId = _state.value.memberId
        try {
            val value = requireApi().sendFax(chatId, id, input)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            check(value.memberId == memberId)
            val current = _state.value
            if (current.selectedChat?.id == chatId) {
                val found = current.messages.any { it.id == value.id }
                _state.value = current.copy(messages = if (found) current.messages.map { if (it.id == value.id) value else it }
                    else current.messages + value)
            }
            return value
        } catch (failure: Exception) {
            if (failure is CancellationException) throw failure
            handleRejectedChatMutation(failure, chatId, fence, session)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            throw failure
        }
    }

    internal suspend fun accountPlan(action: AccountPlanAction): AccountPlan {
        check(_state.value.signedIn || _state.value.phoneVerificationRequired)
        val fence = presentationAuthorityFence()
        try {
            val value = requireApi().accountPlan(action)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            return value
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            throw failure
        }
    }

    internal suspend fun accountPhone(action: AccountPhoneAction): MemberPhone {
        check(_state.value.signedIn || _state.value.phoneVerificationRequired)
        val fence = presentationAuthorityFence()
        try {
            val value = requireApi().accountPhone(action)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            if (value.verifiedPhone != null && _state.value.phoneVerificationRequired) {
                connect(_state.value.serverUrl).join()
            } else if (value.verifiedPhone == null && action == AccountPhoneAction.Remove) {
                connect(_state.value.serverUrl).join()
            }
            return value
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
            throw failure
        }
    }

    internal suspend fun updateAccountName(displayName: String): Member {
        val memberId = requireNotNull(_state.value.memberId)
        val fence = presentationAuthorityFence()
        val client = requireApi()
        client.updateAccountName(displayName)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        val member = client.readMember(memberId)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        check(member.id == memberId) { localized("Account changed.") }
        return member
    }

    internal suspend fun memberPosts(id: String, offset: Long): Page<ContentSummary> {
        val fence = presentationAuthorityFence()
        val value = requireApi().memberPosts(id, offset)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun memberComments(id: String, offset: Long): Page<AuthoredComment> {
        val fence = presentationAuthorityFence()
        val value = requireApi().memberComments(id, offset)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return value
    }

    internal suspend fun memberConnection(id: String): MemberConnection? {
        val fence = presentationAuthorityFence()
        val memberId = requireNotNull(_state.value.memberId)
        val connection = requireApi().memberConnection(id)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        // Keep only the open Chat's Connections plus this one profile. Browsing
        // profiles must not accumulate another Member directory in memory.
        val participants = _state.value.selectedChat?.participantIds.orEmpty()
        val retained = _state.value.memberConnections.filter { existing ->
            !existing.involves(memberId, id) && participants.any { existing.involves(memberId, it) }
        }
        if (connection != null) {
            check(connection.involves(memberId, id)) { localized("Basstok returned a mismatched Member Connection.") }
        }
        _state.value = _state.value.copy(memberConnections = retained + listOfNotNull(connection))
        return connection
    }

    internal suspend fun renameCommunity(name: String) { requireFounderActivation(); requireApi().renameAccount(name) }
    internal suspend fun setNotificationsPaused(paused: Boolean) { requireFounderActivation(); requireApi().setNotificationsPaused(paused) }
    internal suspend fun setCommunityAudience(label: SystemLabel?) { requireFounderActivation(); requireApi().replaceAccountAudience(label) }
    internal suspend fun setMemberRole(id: String, label: SystemLabel?) { requireFounderActivation(); requireApi().replaceMemberRole(id, label) }
    internal suspend fun setMemberSupporter(id: String, supporter: Boolean) { requireFounderActivation(); requireApi().setMemberSupporter(id, supporter) }

    internal suspend fun setOfficialApp(
        app: ManagedApp, installed: Boolean, welcomeMessage: String?,
    ) {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        requireApi().setOfficialApp(app, installed, welcomeMessage)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            throw CancellationException(localized("Account changed."))
        }
    }

    internal fun beginContentAttachmentScope(contentId: String): StagedAttachmentScope? {
        if (_state.value.selectedContent?.id != contentId) return null
        return beginAttachmentScope(StagedAttachmentKind.Content, contentId)
    }

    internal fun beginChatAttachmentScope(chatId: String): StagedAttachmentScope? {
        if (_state.value.selectedChat?.id != chatId) return null
        return beginAttachmentScope(StagedAttachmentKind.Chat, chatId)
    }

    internal fun beginContentCreateAttachmentScope(): StagedAttachmentScope? =
        beginAttachmentScope(StagedAttachmentKind.ContentCreate, "new-content")

    private fun beginAttachmentScope(
        kind: StagedAttachmentKind,
        resourceId: String,
    ): StagedAttachmentScope? {
        if (_state.value.memberId == null ||
            activeAttachmentScopes.size >= MaximumActiveAttachmentScopes) return null
        val scope = StagedAttachmentScope(
            communityOrigin = _state.value.serverUrl,
            accountId = _state.value.resolvedAccountId ?: return null,
            memberId = _state.value.memberId ?: return null,
            sessionGeneration = sessionAuthorizationGeneration,
            kind = kind,
            resourceId = resourceId,
            instanceId = UUID.randomUUID().toString(),
        )
        activeAttachmentScopes += scope
        return scope
    }

    internal fun stageAttachments(
        scope: StagedAttachmentScope,
        uris: List<Uri>,
        accepted: (List<Uri>) -> Unit,
    ) {
        viewModelScope.launch {
            try {
                attachmentOwnershipMutex.withLock {
            val distinctCandidates = uris.distinct()
            val candidates = distinctCandidates.take(8)
            if (!acceptsAttachmentScope(scope)) {
                cleanupUnownedPendingAssetsOrQuarantineLocked(
                    distinctCandidates.map(Uri::toString),
                )
                return@launch
            }
            val operationGeneration = stagedAttachmentOperationFence.begin(scope)
            fun acceptsOperation(): Boolean =
                stagedAttachmentOperationFence.accepts(scope, operationGeneration) &&
                    acceptsAttachmentScope(scope)
            val existing = stagedAttachments.values
                .filter { it.scope == scope }
                .associateBy(StagedAttachment::uri)
            cleanupUnownedPendingAssetsOrQuarantineLocked(
                distinctCandidates.drop(8)
                    .filterNot { it.toString() in existing }
                    .map(Uri::toString),
            )
            if (!acceptsOperation()) {
                abandonStagedAttachmentOperation(
                    scope,
                    candidates.map(Uri::toString),
                )
                return@launch
            }
            val replacements = candidates.map { uri ->
                existing[uri.toString()] ?: StagedAttachment(
                    id = UUID.randomUUID().toString(),
                    scope = scope,
                    uri = uri.toString(),
                )
            }
            val additions = replacements.filterNot { it.uri in existing }
            if (stagedAttachments.size - existing.size + replacements.size >
                MaximumStagedAttachments) {
                cleanupUnownedPendingAssetsOrQuarantineLocked(
                    additions.map(StagedAttachment::uri),
                )
                if (acceptsOperation()) {
                    _state.value = _state.value.copy(
                        error = localized("Remove an attachment before adding another."),
                    )
                }
                return@launch
            }
            // Retained grants and owned capture files become durably owned
            // before the prior selection is cleaned. The bounded overlap is
            // kept until both cleanup and the final registry replacement are
            // proven, so no suspension can leave a file without an owner.
            val replacementOwnership = stagedAttachments.values + additions
            try {
                persistStagedAttachments(replacementOwnership)
            } catch (_: Exception) {
                cleanupUnownedPendingAssetsOrQuarantineLocked(
                    additions.map(StagedAttachment::uri),
                )
                if (acceptsOperation()) {
                    _state.value = _state.value.copy(
                        error = localized("Couldn’t retain those attachments safely."),
                    )
                }
                return@launch
            }
            if (!acceptsOperation()) {
                abandonStagedAttachmentOperation(
                    scope,
                    additions.map(StagedAttachment::uri),
                )
                return@launch
            }
            additions.forEach { stagedAttachments[it.id] = it }
            try {
                retainDocumentUris(additions)
            } catch (_: Exception) {
                val additionIds = additions.mapTo(mutableSetOf(), StagedAttachment::id)
                discardStagedAttachmentsLocked { staged -> staged.id in additionIds }
                // takePersistableUriPermission can fail after retaining an
                // earlier URI in this batch, so repeat exact unowned cleanup.
                cleanupUnownedPendingAssetsOrQuarantineLocked(
                    additions.map(StagedAttachment::uri),
                )
                if (acceptsOperation()) {
                    _state.value = _state.value.copy(
                        error = localized("Couldn’t retain those attachments safely."),
                    )
                }
                return@launch
            }
            if (!acceptsOperation()) {
                abandonStagedAttachmentOperation(
                    scope,
                    additions.map(StagedAttachment::uri),
                )
                return@launch
            }
            val replaced = stagedAttachments.values
                .filter { it.scope == scope && it.uri !in replacements.map(StagedAttachment::uri) }
            val finalOwnership = stagedAttachments.values
                .filterNot { it.scope == scope } + replacements
            if (!cleanupPendingAssetsWithoutOwnersLocked(
                    uris = replaced.map(StagedAttachment::uri),
                    remainingStagedAttachments = finalOwnership,
                ).succeeded) {
                if (acceptsOperation()) {
                    invalidateAttachmentScope(scope)
                    discardStagedAttachmentsLocked { it.scope == scope }
                    _state.value = _state.value.copy(
                        error = localized("Couldn’t replace those attachments safely."),
                    )
                } else {
                    abandonStagedAttachmentOperation(
                        scope,
                        replacements.map(StagedAttachment::uri),
                    )
                }
                return@launch
            }
            if (!acceptsOperation()) {
                abandonStagedAttachmentOperation(
                    scope,
                    replacements.map(StagedAttachment::uri),
                )
                return@launch
            }
            try {
                persistStagedAttachments(finalOwnership)
            } catch (_: Exception) {
                // The durable overlap remains a safe cleanup owner. A later
                // discard or process restore can repeat the already-completed
                // cleanup before removing it.
                if (acceptsOperation()) {
                    invalidateAttachmentScope(scope)
                    discardStagedAttachmentsLocked { it.scope == scope }
                    _state.value = _state.value.copy(
                        error = localized("Couldn’t replace those attachments safely."),
                    )
                } else {
                    abandonStagedAttachmentOperation(
                        scope,
                        replacements.map(StagedAttachment::uri),
                    )
                }
                return@launch
            }
            if (!acceptsOperation()) {
                abandonStagedAttachmentOperation(
                    scope,
                    replacements.map(StagedAttachment::uri),
                )
                return@launch
            }
            replaced.forEach { stagedAttachments.remove(it.id) }
            replacements.forEach { stagedAttachments[it.id] = it }
            accepted(replacements.map { Uri.parse(it.uri) })
                }
            } catch (_: UnsafePendingAssetCleanupException) {
                invalidateSessionForUnsafeRetryPersistence()
            }
        }
    }

    internal fun discardStagedAttachmentScope(scope: StagedAttachmentScope) {
        invalidateAttachmentScope(scope)
        viewModelScope.launch {
            discardStagedAttachments { it.scope == scope }
        }
    }

    private fun invalidateAttachmentScope(scope: StagedAttachmentScope) {
        activeAttachmentScopes -= scope
        stagedAttachmentOperationFence.invalidate(scope)
    }

    private suspend fun abandonStagedAttachmentOperation(
        scope: StagedAttachmentScope,
        candidateUris: Collection<String>,
    ) {
        if (!acceptsAttachmentScope(scope)) {
            discardStagedAttachmentsLocked { it.scope == scope }
        }
        cleanupUnownedPendingAssetsOrQuarantineLocked(candidateUris)
    }

    private fun acceptsAttachmentScope(scope: StagedAttachmentScope): Boolean {
        if (scope !in activeAttachmentScopes ||
            !scope.accepts(
                _state.value.serverUrl,
                _state.value.resolvedAccountId,
                _state.value.memberId,
                sessionAuthorizationGeneration,
                scope.kind,
                scope.resourceId,
            )) return false
        return when (scope.kind) {
            StagedAttachmentKind.Content ->
                _state.value.selectedContent?.id == scope.resourceId
            StagedAttachmentKind.Chat ->
                _state.value.selectedChat?.id == scope.resourceId
            StagedAttachmentKind.ContentCreate -> scope.resourceId == "new-content"
        }
    }

    fun createChat(participants: List<String>, title: String?, done: (Chat) -> Unit) = launch {
        require(participants.size < 2 || !encryptedGroupsSelected(communicationOwner())) {
            localized("This group needs Basstok phone numbers or addresses from New message.")
        }
        val fence = requireNotNull(currentPendingChatCreateFence()) {
            localized("Chat creation requires an authenticated community.")
        }
        val prepared = preparePersistedPendingChatCreate(
            fence, participants, title,
        )
        if (!pendingChatCreates.beginDelivery(prepared)) return@launch
        try {
            if (!pendingChatCreates.containsExact(prepared) ||
                !prepared.belongsTo(currentPendingChatCreateFence())) return@launch
            deliverPendingChatCreate(prepared, navigate = true, done = done)
        } catch (failure: Exception) {
            if (!prepared.belongsTo(currentPendingChatCreateFence())) return@launch
            throw failure
        } finally {
            pendingChatCreates.finishDelivery(prepared)
        }
    }

    fun requestMemberConnection(memberId: String) = launch {
        val fence = presentationAuthorityFence()
        _state.value = _state.value.copy(connectionMutationMemberId = memberId)
        try {
            val connection = requireApi().requestMemberConnection(memberId)
            if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                replaceMemberConnection(connection)
            }
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        } finally {
            if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                _state.value = _state.value.copy(connectionMutationMemberId = null)
            }
        }
    }

    fun acceptMemberConnection(memberId: String) = launch {
        val fence = presentationAuthorityFence()
        _state.value = _state.value.copy(connectionMutationMemberId = memberId)
        try {
            val connection = requireApi().acceptMemberConnection(memberId)
            if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                replaceMemberConnection(connection)
            }
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        } finally {
            if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                _state.value = _state.value.copy(connectionMutationMemberId = null)
            }
        }
    }

    fun removeMemberConnection(memberId: String) = launch {
        val fence = presentationAuthorityFence()
        _state.value = _state.value.copy(connectionMutationMemberId = memberId)
        try {
            requireApi().removeMemberConnection(memberId)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
            val currentMemberId = _state.value.memberId
            _state.value = _state.value.copy(
                memberConnections = _state.value.memberConnections.filterNot { connection ->
                    currentMemberId != null && connection.involves(currentMemberId, memberId)
                },
            )
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        } finally {
            if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                _state.value = _state.value.copy(connectionMutationMemberId = null)
            }
        }
    }

    internal fun presentCall(launch: AndroidCallLaunch) {

        val state = _state.value
        val memberId = state.memberId ?: return
        if (!state.signedIn || _callLaunch.value != null) return
        val allowed = when (launch) {
            is AndroidCallLaunch.Start -> (state.selectedChat?.takeIf { it.id == launch.chatId }
                ?: state.chats.firstOrNull { it.id == launch.chatId })
                ?.canStartCall(memberId, state.memberConnections) == true
            is AndroidCallLaunch.Answer -> launch.call.status != CallStatus.Ended &&
                launch.call.participants.any { it.memberId == memberId && !it.joined }
        }
        if (allowed) _callLaunch.value = launch
    }

    internal fun dismissCall() { _callLaunch.value = null }

    suspend fun calls(): List<BasstokCall> {
        val owner = communicationOwner() ?: return emptyList()
        return communication(owner) { nativeCalls(owner) }
    }

    suspend fun startCall(chatId: String, media: CallMedia, outboundKbps: Int): BasstokCall {
        val owner = requireNotNull(communicationOwner())
        val state = _state.value
        val chat = state.selectedChat?.takeIf { it.id == chatId } ?: state.chats.firstOrNull { it.id == chatId }
        checkNotNull(chat) { localized("The Chat is unavailable.") }
        check(chat.canStartCall(owner.memberId, state.memberConnections)) {
            localized("Connect with every participant before starting a call.")
        }
        val participants = chat.participantIds.map { MemberIdentity(owner.accountId, it) }
        return communication(owner) { startNativeCall(owner, participants, media, outboundKbps) }
    }

    internal suspend fun call(current: BasstokCall, isCurrent: () -> Boolean): BasstokCall =
        callRequest(requireNotNull(communicationOwner()), isCurrent) { requireCurrent ->
            nativeCall(current, requireCurrent)
        }

    private suspend fun callRequest(
        owner: MemberIdentity,
        isCurrent: () -> Boolean,
        request: suspend BasstokApi.(() -> Unit) -> BasstokCall,
    ): BasstokCall {
        val fence = presentationAuthorityFence()
        return communication(owner) {
            val client = this
            request.invoke(client) {
                if (api !== client || fence != presentationAuthorityFence() || owner != communicationOwner() ||
                    !isCurrent()) throw CancellationException()
            }
        }
    }

    internal suspend fun callIce(current: BasstokCall, endpoint: String): CallIceConfiguration {
        val owner = requireNotNull(communicationOwner())
        check(requireJoinedCallEndpoint(current, owner) == endpoint)
        return communication(owner) { nativeCallIce(current, endpoint) }
    }

    internal suspend fun observeCallMedia(current: BasstokCall, endpoint: String, peer: String) {
        val owner = requireNotNull(communicationOwner())
        check(requireJoinedCallEndpoint(current, owner) == endpoint)
        communication(owner) { observeNativeCallMedia(current, endpoint, peer) }
    }

    private fun requireJoinedCallEndpoint(current: BasstokCall, owner: MemberIdentity): String {
        check(current.endpointState == CallEndpointState.this_session)
        val participant = current.participants.single {
            it.accountId == owner.accountId && it.memberId == owner.memberId
        }
        check(participant.joined)
        return checkNotNull(participant.endpointId)
    }

    suspend fun joinCall(current: BasstokCall, outboundKbps: Int): BasstokCall {
        val owner = requireNotNull(communicationOwner())
        check(current.endpointState != CallEndpointState.other_session)
        val endpoint = current.participants.single { it.accountId == owner.accountId && it.memberId == owner.memberId }.endpointId
        return communication(owner) { joinNativeCall(current, endpoint, outboundKbps) }
    }

    suspend fun leaveCall(current: BasstokCall) {
        val owner = communicationOwner() ?: return
        if (current.endpointState == CallEndpointState.other_session) return
        val endpoint = current.participants.single { it.accountId == owner.accountId && it.memberId == owner.memberId }.endpointId
        communication(owner) { leaveNativeCall(current, endpoint) }
    }

    internal suspend fun signalCall(
        current: BasstokCall,
        kind: CallSignalKind,
        peer: CallParticipant,
        sessionDescription: String? = null,
        candidate: String? = null,
        sdpMid: String? = null,
        sdpMLineIndex: Int? = null,
        isCurrent: () -> Boolean,
    ): BasstokCall {
        val owner = requireNotNull(communicationOwner())
        val endpoint = requireJoinedCallEndpoint(current, owner)
        return callRequest(owner, isCurrent) { requireCurrent ->
            signalNativeCall(current, endpoint, peer, kind, sessionDescription, candidate, sdpMid, sdpMLineIndex,
                requireCurrent)
        }
    }

    suspend fun setCallRecordingConsent(current: BasstokCall, accepted: Boolean): BasstokCall {
        val owner = requireNotNull(communicationOwner())
        val endpoint = requireJoinedCallEndpoint(current, owner)
        return communication(owner) { nativeCallRecordingConsent(current, endpoint, accepted) }
    }

    suspend fun uploadCallRecording(call: BasstokCall, file: java.io.File, assetId: String): Asset =
        communication(requireNotNull(communicationOwner())) { uploadCallRecording(call, file, assetId) }

    internal suspend fun discardPendingCallRecording(file: File): Boolean =
        withContext(NonCancellable) {
            withContext(Dispatchers.IO) {
                discardQuarantinedCallRecording(
                    getApplication<Application>().filesDir,
                    file,
                )
            }
        }
    internal fun discardUnstagedAttachment(uri: Uri) {
        viewModelScope.launch {
            cleanupUnownedPendingAssetsOrQuarantine(listOf(uri.toString()))
        }
    }
    suspend fun observeCallEvents(memberId: String, receive: suspend () -> Unit) {
        val epoch = sessionAuthorizationGeneration
        callSignals.collect {
            if (epoch != sessionAuthorizationGeneration || _state.value.memberId != memberId) throw CancellationException()
            if (foreground) receive()
        }
    }

    fun assetPlayback(id: String): AssetPlayback = requireApi().assetPlayback(id)
    internal suspend fun memberAvatar(id: String, maximumPixels: Int = 160): android.graphics.Bitmap? {
        val fence = presentationAuthorityFence()
        return try {
            val bytes = requireApi().memberAvatar(id) ?: return null
            val image = withContext(Dispatchers.Default) { avatarThumbnail(bytes, maximumPixels) }
            image.takeIf { fence.accepts(presentationGeneration, sessionAuthorizationGeneration) }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // The ordinary API path handles session expiry; a missing or
            // unavailable photo leaves the Member's readable initial intact.
            null
        }
    }
    fun assetPlaybackUnauthorized(access: AssetPlayback) {
        val rejectedSession = access.credential ?: return
        viewModelScope.launch { expireSessionIfCurrent(rejectedSession) }
    }

    fun refreshActivity() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val page = try {
            requireApi().notifications()
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            notifications = page.items,
            notificationNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }
    fun loadMoreActivity() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val offset = _state.value.notificationNextOffset ?: return@launch
        val page = try {
            requireApi().notifications(offset)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            notifications = (_state.value.notifications + page.items).distinctBy(Notification::id),
            notificationNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }
    private fun advancePushNavigation() {
        cancelInitialPersonalWelcome()
        pushNavigationGeneration++
        notificationConnectAttempt?.let { attempt ->
            latestConnectAttemptFence.runIfCurrent(attempt) {
                latestConnectAttemptFence.invalidate()
                _state.value = _state.value.copy(busy = false, refreshing = false)
            }
        }
        notificationConnectAttempt = null
    }

    internal suspend fun openActivityPush(tap: ActivityPushTap) {
        val session = activeSession
        val fence = presentationAuthorityFence()
        advancePushNavigation()
        val navigation = pushNavigationGeneration
        try {
            val destination = ActivityPushRuntime.resolveTap(getApplication<Application>(), tap)
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) || navigation != pushNavigationGeneration) return
            if (destination == null) {
                _state.value = _state.value.copy(notice = localized("This notification is no longer available."))
                return
            }
            val binding = destination.binding
            fun matches() = activeSession?.let { it.origin == binding.origin &&
                pushSessionFingerprint(it.origin, it.token) == binding.sessionFingerprint } == true &&
                _state.value.resolvedAccountId == binding.accountId && _state.value.memberId == binding.memberId
            if (!matches()) {
                var admitted = false
                connect(binding.origin, silent = true, notificationNavigation = navigation) { admitted = it && matches() }.join()
                if (!admitted) return
            }
            if (navigation != pushNavigationGeneration || !matches() ||
                !withContext(Dispatchers.IO) { ActivityPushRuntime.acceptsDestination(getApplication<Application>(), destination) }) return
            if (navigation == pushNavigationGeneration && matches()) openNotification(destination.notification)
        } catch (failure: Exception) {
            if (failure is CancellationException && failure !is kotlinx.coroutines.TimeoutCancellationException) throw failure
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) || navigation != pushNavigationGeneration) return
            if (failure is ApiFailure && failure.status == 401 && session != null &&
                withContext(Dispatchers.IO) { settings.session(session.origin) != session }) expireSessionIfCurrent(session)
            else _state.value = _state.value.copy(notice = localized("Could not open this notification. Check Activity when you are connected."))
        }
    }

    internal suspend fun notificationPreferences(): Boolean {
        val fence = presentationAuthorityFence()
        val client = requireApi()
        val enabled = client.notificationPreferences()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return enabled
    }

    internal suspend fun saveNotificationPreferences(enabled: Boolean): Boolean {
        val fence = presentationAuthorityFence()
        val client = requireApi()
        client.saveNotificationPreferences(enabled)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        val current = client.notificationPreferences()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException(localized("Account changed."))
        return current
    }

    fun openNotification(item: Notification) {
        val client = api ?: return
        // Navigation intent wins immediately. A slower best-effort read
        // acknowledgement must never reorder two notification taps.
        if (item.chatId != null) openChat(item.chatId, item.messageId)
        else if (item.contentId != null) openContent(item.contentId, item.commentId)
        viewModelScope.launch {
            runCatching { client.markNotification(item.id) }
        }
    }
    fun search(text: String) = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val query = text.trim()
        val page = try {
            requireApi().search(query)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            searchResults = page.items,
            searchQuery = query,
            searchNextOffset = page.nextOffset,
        )
    }
    fun loadMoreSearch() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val offset = _state.value.searchNextOffset ?: return@launch
        val page = try {
            requireApi().search(_state.value.searchQuery, offset)
        } catch (failure: ApiFailure) {
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            if (!failure.isDefinitivePresentationClosure) throw failure
            revokeAccountPresentation()
            return@launch
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            searchResults = (_state.value.searchResults + page.items).distinctBy(SearchHit::contentId),
            searchNextOffset = page.nextOffset,
        )
    }

    fun handleDeepLink(uri: Uri) {
        CloudflareReturn.parse(uri.toString())?.let {
            if (_state.value.signedIn && it.accountId == _state.value.resolvedAccountId) _cloudflareReturn.value = it
            return
        }
        if (uri.scheme != "basstok") return
        when (uri.host ?: uri.path?.trim('/')) {
            "content" -> uri.getQueryParameter("content_id")?.let { openContent(it, uri.getQueryParameter("comment_id")) }
            "chat" -> uri.getQueryParameter("chat_id")?.let { openChat(it, uri.getQueryParameter("message_id")) }
        }
    }
    internal fun activatePhoneSetup() = launch { requireFounderActivation() }

    private suspend fun requireFounderActivation() {
        if (_state.value.accountSafety?.pendingInitialFounder != true) return
        val fence = presentationAuthorityFence()
        check(founderActivation == null) { localized("Finish the pending administration change first.") }
        val waiting = kotlinx.coroutines.CompletableDeferred<Unit>()
        founderActivation = waiting
        _founderActivationRequested.value = true
        try {
            waiting.await()
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration))
                throw CancellationException("Account changed.")
            val safety = requireApi().accountSafety()
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration))
                throw CancellationException("Account changed.")
            check(!safety.pendingInitialFounder) { localized("Verify your recovery email before retrying.") }
            _state.value = _state.value.copy(accountSafety = safety)
        } finally {
            founderActivation = null
            _founderActivationRequested.value = false
        }
    }

    internal fun finishFounderActivation(retry: Boolean) {
        if (retry && _state.value.signedIn && _state.value.accountSafety?.pendingInitialFounder == false)
            founderActivation?.complete(Unit)
        else founderActivation?.cancel()
    }

    private data class PendingPasskey(
        val origin: String, val action: PasskeyAction, val generation: Long,
        val input: List<String>, val createdAt: Long,
        val body: org.json.JSONObject,
    )
    internal fun join(hostname: String, createAccount: Boolean = false,
        stillCurrent: () -> Boolean = { true }, invitation: AccountInvitation? = null,
        done: () -> Unit) = completeSignIn(done, stillCurrent) {
        check(createAccount || hostname.isNotEmpty() || activeSession == null) {
            localized("Sign out before signing in to another account.")
        }
        val fence = presentationAuthorityFence()
        val create = createAccount || hostname.isNotEmpty()
        check(create || _state.value.serverUrl != BasstokHostingOrigin) { localized("Phone verification is required.") }
        check(!create || activeSession != null && _state.value.signedIn) { localized("Phone verification is required.") }
        val client = if (create) BasstokApi("https://basstok.com") else requireApi().sessionAuthenticationClient()
        if (!stillCurrent() || !fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException("Community changed.")
        check(invitation == null || !create && invitation.origin == client.baseUrl) {
            localized("Unexpected community address.")
        }
        val joinInput = invitation?.token.orEmpty()
        val completion = if (create) {
            val pending = pendingAccountCreation ?: withContext(Dispatchers.IO) { settings.pendingCreation() }
                ?: PendingAccountCreation(hostname, newSessionToken())
            check(pending.hostname == hostname) { localized("Account creation is not confirmed. Retry before adding another account.") }
            withContext(Dispatchers.IO) { settings.savePendingCreation(pending) }
            pendingAccountCreation = pending
            pending.completion
        } else {
            val pending = pendingJoin?.takeIf { it.matches(client.baseUrl, sessionAuthorizationGeneration, joinInput) }
                ?: PendingSessionJoin(client.baseUrl, sessionAuthorizationGeneration, joinInput, newSessionToken()).also { pendingJoin = it }
            pending.completion
        }
        val body = org.json.JSONObject().put("completion_token", completion)
        if (create) {
            val source = checkNotNull(activeSession)
            val sourceAccount = checkNotNull(_state.value.resolvedAccountId)
            body.put("hostname", hostname).put("privacy", "private")
                .put("source_account_id", sourceAccount).put("source_session_token", source.token)
        }
        invitation?.let { body.put("invitation_token", it.token) }
        try { client.join(body, create) }
        catch (failure: ApiFailure) {
            if (stillCurrent() && fence.accepts(presentationGeneration, sessionAuthorizationGeneration) && !failure.retryable) {
                if (create && failure.status in listOf(400, 401, 403)) {
                    pendingAccountCreation?.let { withContext(Dispatchers.IO) { settings.clearPendingCreation(it) } }
                    pendingAccountCreation = null
                }
                if (!create) pendingJoin = null
            }
            throw failure
        }
    }

    internal fun addPasskey(context: android.content.Context) = accountSecurityAction { client ->
        val fence = presentationAuthorityFence()
        val authenticated = client.authenticationClient(authenticated = true)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException("Community changed.")
        performPasskey(context, authenticated, PasskeyAction.Add)
        localized("Passkey added.")
    }

    internal fun completeFounder(link: FounderLink, done: () -> Unit) = completeSignIn(done) {
        check(!_state.value.signedIn) { localized("Sign out before signing in to another account.") }
        BasstokApi(link.origin).completeFounder(link.completion)
    }

    internal fun requestEmailSignIn(email: String) = launch {
        check(!_state.value.signedIn)
        val fence = presentationAuthorityFence()
        val client = requireApi().sessionAuthenticationClient()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        val pending = PendingEmailSignIn(client.baseUrl, newSessionToken(), sessionAuthorizationGeneration)
        pendingEmailSignIn = pending
        client.requestEmailSignIn(email.trim(), pending.completion)
        if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration))
            _state.value = _state.value.copy(notice = localized("If this email is verified for an account, a sign-in link is on its way. Open or paste it on this requesting device."))
    }

    internal fun emailSignInDenial(link: EmailSignInLink): String? = when {
        _state.value.signedIn -> localized("Sign out before signing in to another account.")
        pendingEmailSignIn?.accepts(link, sessionAuthorizationGeneration) != true ->
            localized("Return to the device that requested this email and paste the link there, or request a fresh sign-in here.")
        else -> null
    }

    internal fun completeEmailSignIn(link: EmailSignInLink, done: () -> Unit) = completeSignIn(done) {
        check(emailSignInDenial(link) == null) { requireNotNull(emailSignInDenial(link)) }
        val pending = pendingEmailSignIn
        require(pending != null && pending.accepts(link, sessionAuthorizationGeneration)) {
            localized("Return to the device that requested this email and paste the link there, or request a fresh sign-in here.")
        }
        BasstokApi(pending.origin).completeEmailSignIn(link.token, pending.completion)
    }

    internal fun authenticate(
        context: android.content.Context, action: PasskeyAction,
        authenticationOrigin: String? = null,
        done: () -> Unit,
    ) = completeSignIn(done) {
        val fence = presentationAuthorityFence()
        val client = when {
            authenticationOrigin != null -> {
                require(managedAuthenticationOrigin(authenticationOrigin) != null)
                BasstokApi(authenticationOrigin).authenticationClient().also {
                    require(it.baseUrl == authenticationOrigin) { localized("The recovery link belongs to a different community.") }
                }
            }
            else -> requireApi().authenticationClient()
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException("Community changed.")
        require(action == PasskeyAction.SignIn)
        requireNotNull(performPasskey(context, client, action))
    }

    private suspend fun performPasskey(
        context: android.content.Context, client: BasstokApi, action: PasskeyAction,
        recoveryToken: String = "",
    ): OriginSession? {
        check(passkeyOperation.tryLock()) { localized("Finish the current passkey request first.") }
        try {
            val signer = installedPasskeySigningSha256(context)
            val fence = presentationAuthorityFence()
            val input = listOf(recoveryToken)
            var pending = pendingPasskey?.takeIf {
                it.origin == client.baseUrl && it.action == action &&
                    it.generation == sessionAuthorizationGeneration && it.input == input &&
                    System.nanoTime() - it.createdAt < 600_000_000_000L
            }
            if (pending == null) {
                pendingPasskey = null
                val completion = newSessionToken()
                val body = org.json.JSONObject().put("completion_token", completion)
                if (action == PasskeyAction.Recover) body.put("recovery_token", recoveryToken)
                val options = client.passkeyOptions(action, body, signer)
                if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration))
                    throw CancellationException("Community changed.")
                val credentialHostname = java.net.URI(client.baseUrl).host
                val response = nativePasskey(context, options, action != PasskeyAction.SignIn, credentialHostname)
                if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration))
                    throw CancellationException("Community changed.")
                val complete = org.json.JSONObject().put("challenge", options.getString("challenge"))
                    .put("response", response).put("completion_token", completion)
                pending = PendingPasskey(client.baseUrl, action, sessionAuthorizationGeneration, input, System.nanoTime(), complete)
                pendingPasskey = pending
            }
            try {
                val result = client.completePasskey(action, pending.body, signer)
                pendingPasskey = null
                return result
            } catch (failure: ApiFailure) {
                if (!failure.retryable) pendingPasskey = null
                throw failure
            }
        } finally {
            passkeyOperation.unlock()
        }
    }

    fun requestRecovery(email: String) = launch {
        val fence = presentationAuthorityFence()
        val client = requireApi().authenticationClient()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        client.requestRecovery(email.trim())
        if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration))
            _state.value = _state.value.copy(notice = localized("If this address has a recoverable account, a recovery email is on its way."))
    }

    internal fun replacePasskey(context: android.content.Context, proof: String, done: () -> Unit) = launch {
        val link = RecoveryLink.parse(proof.trim()) ?: throw IllegalArgumentException(localized("Use the recovery link for this community."))
        val fence = presentationAuthorityFence()
        val client = requireApi().authenticationClient()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        require(link.origin == client.baseUrl) { localized("Use the recovery link for this community.") }
        completeReplacement(context, link, done)
    }

    internal fun replacePasskey(context: android.content.Context, link: RecoveryLink, done: () -> Unit) = launch {
        completeReplacement(context, link, done)
    }

    private suspend fun completeReplacement(context: android.content.Context, link: RecoveryLink, done: () -> Unit) {
        val fence = presentationAuthorityFence()
        val client = BasstokApi(link.origin).authenticationClient()
        require(client.baseUrl == link.origin) { localized("The recovery link belongs to a different community.") }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
        performPasskey(context, client, PasskeyAction.Recover, recoveryToken = link.token)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
        _state.value = _state.value.copy(notice = localized("Passkey replaced. Sign in with your new passkey."))
        done()
    }

    fun verifyRecoveryEmail(email: String, activateManager: Boolean = false) = accountSecurityAction { client ->
        client.verifyRecoveryEmail(email.trim(), activateManager)
        localized("Check your email and verify the address, then return here.")
    }

    fun refreshAccountSafety() = accountSecurityAction { null }

    private fun accountSecurityAction(operation: suspend (BasstokApi) -> String?) = viewModelScope.launch {
        if (!_state.value.signedIn || _state.value.accountSecurity.busy) return@launch
        val fence = presentationAuthorityFence()
        val client = requireApi()
        _state.value = _state.value.copy(accountSecurity = AccountSecurityState(busy = true))
        try {
            val notice = operation(client)
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            val safety = client.accountSafety()
            if (!fence.acceptsSession(sessionAuthorizationGeneration)) return@launch
            _state.value = _state.value.copy(accountSafety = safety, accountSecurity = AccountSecurityState(notice = notice))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (fence.acceptsSession(sessionAuthorizationGeneration))
                _state.value = _state.value.copy(accountSecurity = AccountSecurityState(error = userMessage(failure)))
        } finally {
            if (fence.acceptsSession(sessionAuthorizationGeneration))
                _state.value = _state.value.copy(accountSecurity = _state.value.accountSecurity.copy(busy = false))
        }
    }

    private fun completeSignIn(
        done: () -> Unit,
        stillCurrent: () -> Boolean = { true },
        expectedAccountId: String? = null,
        requirePhoneControl: Boolean = false,
        newPersonalPhoneAccount: Boolean = false,
        admit: suspend () -> OriginSession,
    ): Job {
        var acceptsCompletion = stillCurrent
        return launch(stillCurrent = { acceptsCompletion() }) {
            if (!stillCurrent()) return@launch
            check(sessionEntryOperation.tryLock()) { localized("Finish the current sign-in first.") }
            try {
                participantSearchController.reset()
                val admissionFence = presentationAuthorityFence()
                val entryNavigation = pushNavigationGeneration
                val priorSession = activeSession
                val candidate = admit()
                val sessionToken = candidate.token
                val client = BasstokApi(candidate.origin)
                val candidateClient = BasstokApi(
                    client.baseUrl,
                    admittedSession = candidate,
                    onUnauthorized = ::expireSessionIfCurrent,
                )
                if (!stillCurrent() || !admissionFence.accepts(
                        presentationGeneration,
                        sessionAuthorizationGeneration,
                    )) {
                    runCatching { candidateClient.signOut() }
                    return@launch
                }

                if (expectedAccountId != null || requirePhoneControl) {
                    val candidateAccount = client.context()
                    check(expectedAccountId == null || candidateAccount == expectedAccountId) {
                        localized("Unexpected account address.")
                    }
                    if (requirePhoneControl) {
                        check(candidateClient.sessionState().admitted && candidateClient.accountPhone().verifiedPhone != null) {
                            localized("Phone verification is required.")
                        }
                    }
                    if (!stillCurrent() || !admissionFence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                        return@launch
                    }
                }

                // The prior principal's presentation, retries, and staged files must
                // be gone before the candidate can become locally active.
                val quarantined = _state.value.withAccountPresentationRevoked()
                val admissionAttempt = commitUnauthenticatedPresentation(quarantined)
                val quarantineGeneration = sessionAuthorizationGeneration
                fun acceptsAdmission(): Boolean =
                    latestConnectAttemptFence.accepts(admissionAttempt) &&
                        quarantineGeneration == sessionAuthorizationGeneration
                acceptsCompletion = ::acceptsAdmission
                try {
                    withContext(NonCancellable) {
                        purgeAttachmentScopes {
                            it.sessionGeneration == admissionFence.sessionGeneration
                        }
                        if (!acceptsAdmission()) return@withContext
                        purgeAllPendingMutations()
                        if (!acceptsAdmission()) return@withContext
                        withContext(Dispatchers.IO) {
                            priorSession?.takeIf { it.origin == candidate.origin }?.let {
                                settings.clearSessionIfMatches(it.origin, it.token)
                            }
                        }
                        if (!acceptsAdmission()) return@withContext
                        saveClosureSnapshotFailClosed()
                    }
                } catch (failure: Exception) {
                    withContext(Dispatchers.IO) {
                        settings.quarantineSessionForUnsafeRetryState()
                    }
                    runCatching { candidateClient.signOut() }
                    throw failure
                }
                if (!acceptsAdmission()) {
                    runCatching { candidateClient.signOut() }
                    return@launch
                }

                val accountId = client.context()
                check(expectedAccountId == null || accountId == expectedAccountId) { localized("Unexpected account address.") }
                if (!acceptsAdmission()) {
                    runCatching { candidateClient.signOut() }
                    return@launch
                }
                val sessionState = nativeAppAdmission.admit(candidateClient, candidate, candidateClient.sessionState(), ::acceptsAdmission)
                val needsPhone = !sessionState.admitted
                val account = if (needsPhone) null else candidateClient.account(accountId)
                if (!acceptsAdmission()) {
                    runCatching { candidateClient.signOut() }
                    return@launch
                }
                val labels = if (needsPhone) emptyList() else candidateClient.labels().items
                if (!acceptsAdmission()) {
                    runCatching { candidateClient.signOut() }
                    return@launch
                }
                val member = sessionState.memberId
                if (!acceptsAdmission()) {
                    runCatching { candidateClient.signOut() }
                    return@launch
                }
                val safety = if (needsPhone) null else candidateClient.accountSafety()
                if (!acceptsAdmission()) {
                    runCatching { candidateClient.signOut() }
                    return@launch
                }
                var recentAccounts = emptyList<String>()
                try {
                    withContext(Dispatchers.IO) {
                        latestConnectAttemptFence.runIfCurrent(admissionAttempt) {
                            settings.saveSession(client.baseUrl, sessionToken, accountId)
                            recentAccounts = settings.rememberBasstok(candidate.origin)
                            pendingAccountCreation?.takeIf { it.completion == candidate.token }?.let {
                                settings.clearPendingCreation(it)
                            }
                        }
                    }
                } catch (failure: Exception) {
                    withContext(NonCancellable) {
                        withContext(Dispatchers.IO) { settings.clearSessionIfMatches(client.baseUrl, sessionToken) }
                        runCatching { candidateClient.signOut() }
                    }
                    throw failure
                }
                if (!acceptsAdmission()) {
                    withContext(Dispatchers.IO) {
                        settings.clearSessionIfMatches(client.baseUrl, sessionToken)
                    }
                    runCatching { candidateClient.signOut() }
                    return@launch
                }
                val signedIn = quarantined.copy(
                    phoneVerificationRequired = needsPhone,
                    busy = false, refreshing = false,
                    destination = if (pendingAccountCreation?.completion == candidate.token)
                        Destination.Basstok else quarantined.destination,
                    serverUrl = client.baseUrl,
                    accountId = accountId,
                    account = account,
                    labels = labels,
                    memberId = member,
                    accountSafety = safety,
                    notice = if (safety == null) null else localized("Signed in."),
                ).withInitialPersonalWelcome(newPersonalPhoneAccount && entryNavigation == pushNavigationGeneration)
                commitActiveSession(candidate, signedIn)
                val enteredPhoneNumber = personalPhoneEntry.number
                personalPhoneEntry.clear()
                if (requirePhoneControl && safety?.termsAccepted == false) {
                    personalPhoneEntry.number = enteredPhoneNumber
                    personalPhoneEntry.reviewingTerms = true
                }
                if (pendingAccountCreation?.completion == candidate.token) pendingAccountCreation = null
                _recentBasstoks.value = recentAccounts
                _state.value = signedIn
                done()
                if (needsPhone || signedIn.initialPersonalWelcomeAwaitingTerms) return@launch
                refresh()
                flushOutbox(); flushPendingChatCreates()
                restartEventObservation()
            } finally { sessionEntryOperation.unlock() }
        }
    }
    fun signOut() = launch {
        val signedOutSession = activeSession
        phoneRuntime.installSession(null, null, null)
        val fence = presentationAuthorityFence()
        participantSearchController.reset()
        leaveChatTypingScope()
        try {
            requireApi().signOut()
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            phoneRuntime.installSession(activeSession, _state.value.resolvedAccountId, _state.value.memberId)
            if (foreground) phoneRuntime.signal()
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        val signedOut = _state.value.withAccountPresentationRevoked().copy(
            notice = localized("Signed out."),
        )
        val signedOutConnectAttempt = commitUnauthenticatedPresentation(signedOut)
        val signedOutFence = presentationAuthorityFence()
        withContext(NonCancellable) {
            try {
                purgeAttachmentScopes { true }
                purgeAllPendingMutations()
                withContext(Dispatchers.IO) {
                    signedOutSession?.let { settings.clearSessionIfMatches(it.origin, it.token) }
                }
                saveClosureSnapshotFailClosed()
            } catch (failure: Exception) {
                withContext(Dispatchers.IO) {
                    settings.quarantineSessionForUnsafeRetryState()
                }
                throw failure
            }
        }
        if (!latestConnectAttemptFence.accepts(signedOutConnectAttempt) ||
            !signedOutFence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            return@launch
        }
        connect(signedOut.serverUrl, silent = true).join()
    }

    fun acceptTerms(displayedVersion: String? = null) = launch {
        val fence = presentationAuthorityFence()
        val version = requireNotNull(_state.value.accountSafety).requiredTermsVersion
        check(displayedVersion == null || displayedVersion == version) {
            getApplication<Application>().getString(R.string.android_account_terms_changed)
        }
        try {
            requireApi().acceptTerms(version)
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        val accepted = requireApi().accountSafety()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.withAcceptedEntryTerms(accepted).copy(notice = localized("Terms accepted."))
        if (accepted.termsAccepted) personalPhoneEntry.clear()
        if (_state.value.initialPersonalWelcomeReady) restartEventObservation()
        flushOutbox()
        flushPendingChatCreates()
        saveSnapshot()
    }

    // Use the existing origin-bound deletion cleanup.
    internal suspend fun deleteCommunity(name: String) {
        requireFounderActivation()
        val fence = presentationAuthorityFence()
        requireApi().deleteAccount(name)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
        clearDeletedCommunity()
    }

    internal suspend fun deletePersonalAccount(target: Account, name: String) {
        check(_state.value.signedIn && _state.value.resolvedAccountId == target.id && name == target.name)
        val fence = presentationAuthorityFence()
        val client = requireApi()
        val current = client.managedAccount()
        check(current.id == target.id && current.name == name) { localized("Account changed.") }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
        client.deleteAccount(name)
        if (!fence.acceptsSession(sessionAuthorizationGeneration)) return
        clearDeletedCommunity(localized("Account deletion requested."))
    }

    private suspend fun clearDeletedCommunity(notice: String? = null) {
        val deletedSession = activeSession
        participantSearchController.reset()
        leaveChatTypingScope()
        val deletedAttempt = commitUnauthenticatedPresentation(AppState(notice = notice))
        api = null
        withContext(NonCancellable) {
            try {
                purgeAttachmentScopes { true }
                purgeAllPendingMutations()
                withContext(Dispatchers.IO) {
                    deletedSession?.let { settings.clearSessionIfMatches(it.origin, it.token) }
                    latestConnectAttemptFence.runIfCurrent(deletedAttempt) { settings.serverUrl = null }
                }
                clearDisposableSnapshot()
            } catch (failure: Exception) {
                withContext(Dispatchers.IO) { settings.quarantineSessionForUnsafeRetryState() }
                throw failure
            }
        }
    }

    fun requestAccountDeletion() = launch { deleteCurrentMembership() }

    internal suspend fun deleteCurrentMembership() {
        check(_state.value.signedIn)
        val fence = presentationAuthorityFence()
        participantSearchController.reset()
        leaveChatTypingScope()
        try {
            requireApi().requestAccountDeletion()
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
        clearDeletedCommunity(localized("Account deletion requested."))
    }

    fun report(kind: SafetySubjectKind, id: String, parentId: String? = null, chatOwnerAccountId: String? = null) = launch {
        val fence = presentationAuthorityFence()
        try {
            requireApi().report(kind, id, parentId, chatOwnerAccountId = chatOwnerAccountId)
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            _state.value = _state.value.copy(notice = localized("Report sent to moderators."))
        }
    }

    fun blockMember(id: String) {
        val owner = communicationOwner() ?: return
        blockMember(MemberIdentity(owner.accountId, id))
    }

    fun blockMember(member: MemberIdentity) = launch {
        val fence = presentationAuthorityFence()
        try {
            requireApi().blockMember(member)
        } catch (failure: Exception) {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                return@launch
            }
            throw failure
        }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        val safety = requireApi().accountSafety()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return@launch
        _state.value = _state.value.copy(
            accountSafety = safety,
            notice = localized("Member blocked."),
        )
        _state.value = _state.value.copy(
            contents = _state.value.contents.filter(::isVisibleAuthor),
            comments = _state.value.comments.filter(::isVisibleAuthor),
            messages = _state.value.messages.filter(::isVisibleAuthor),
        )
    }

    fun consumeMessages() { _state.value = _state.value.copy(error = null, notice = null) }

    internal fun newsClient(): BasstokApi = requireApi()

    internal fun nearbyNewsOwner(): NearbyNewsOwner? {
        val current = _state.value
        val accountId = current.resolvedAccountId ?: return null
        if (!current.connected || current.account?.id != accountId || current.phoneVerificationRequired) return null
        return NearbyNewsOwner(current.serverUrl, accountId, current.memberId.takeIf { current.signedIn })
    }

    internal fun acceptsNearbyNewsOwner(owner: NearbyNewsOwner, fence: PresentationAuthorityFence): Boolean =
        owner == nearbyNewsOwner() && fence == presentationAuthorityFence()

    internal fun nearbyNewsEnabled(owner: NearbyNewsOwner, fence: PresentationAuthorityFence): Boolean =
        acceptsNearbyNewsOwner(owner, fence) && settings.nearbyNewsEnabled(owner)

    internal fun setNearbyNewsEnabled(owner: NearbyNewsOwner, fence: PresentationAuthorityFence, enabled: Boolean): Boolean =
        acceptsNearbyNewsOwner(owner, fence) && settings.setNearbyNewsEnabled(owner, enabled)

    internal suspend fun savedNewsClients(): List<Pair<String, BasstokApi>> {
        val fence = presentationAuthorityFence()
        val current = _state.value.resolvedAccountId
        val sessions = withContext(Dispatchers.IO) { settings.savedNewsSessions() }
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
        return sessions.filter { (id, session) -> id != current && session.origin != _state.value.serverUrl }
            .distinctBy { it.first }
            .map { (id, session) -> id to BasstokApi(session.origin, session, ::expireSessionIfCurrent) }
    }

    internal suspend fun channelStatistics(owner: MemberIdentity, fence: PresentationAuthorityFence): ChannelStatistics {
        fun current() = owner == communicationOwner() && fence == presentationAuthorityFence() &&
            _state.value.canReadChannelStatistics()
        if (!current()) throw CancellationException()
        val statistics = requireApi().channelStatistics()
        kotlinx.coroutines.currentCoroutineContext().ensureActive()
        if (!current()) throw CancellationException()
        return statistics
    }

    internal suspend fun renameNewsChannel(name: String) = updateNewsChannel { renameAccount(name) }

    internal suspend fun setNewsChannelAudience(audience: SystemLabel?) =
        updateNewsChannel { replaceAccountAudience(audience) }

    private suspend fun updateNewsChannel(operation: suspend BasstokApi.() -> Account) {
        val fence = presentationAuthorityFence()
        val account = requireApi().operation()
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) throw CancellationException()
        check(account.id == _state.value.resolvedAccountId)
        _state.value = _state.value.copy(account = account)
        saveSnapshot()
    }

    private fun requireApi() = api ?: error(localized("Connect to a community first."))

    private fun isVisibleAuthor(value: Any): Boolean {
        val state = _state.value
        val memberId = when (value) {
            is ContentSummary -> value.author.memberId
            is Content -> value.author.memberId
            is Comment -> value.author.memberId
            is Message -> value.memberId
            else -> null
        }
        val accountId = if (value is Message) value.authorAccountId
            ?: state.selectedChat?.takeUnless { it.hasForeignMembers() }?.ownerAccountId
        else state.resolvedAccountId
        return memberId == null || accountId == null ||
            MemberIdentity(accountId, memberId) !in state.accountSafety?.blockedMembers.orEmpty()
    }

    fun setForeground(active: Boolean) {
        if (!active && _state.value.initialPersonalWelcomeReady) cancelInitialPersonalWelcome()
        if (active) {
            phoneRuntime.setForeground(true)
            ActivityPushRuntime.retry(getApplication<Application>())
        }
        if (foreground != active) {
            foreground = active
            if (active && _state.value.signedIn) refreshAccountSafety()
            restartEventObservation()
        }
        if (!active) phoneRuntime.setForeground(false)
    }

    private fun isSelectedChat(target: ChatLocator?): Boolean {
        val state = _state.value
        return target != null && state.selectedChat?.locator(state.resolvedAccountId) == target
    }

    private fun showChatTyping(target: ChatLocator) {
        if (!isSelectedChat(target)) return
        typingExpiry?.cancel()
        _state.value = _state.value.copy(someoneTypingInSelectedChat = true)
        typingExpiry = viewModelScope.launch {
            delay(5_000L)
            if (isSelectedChat(target)) {
                _state.value = _state.value.copy(someoneTypingInSelectedChat = false)
            }
            typingExpiry = null
        }
    }

    private fun clearIncomingChatTyping() {
        typingExpiry?.cancel()
        typingExpiry = null
        if (_state.value.someoneTypingInSelectedChat) {
            _state.value = _state.value.copy(someoneTypingInSelectedChat = false)
        }
    }

    private fun leaveChatTypingScope() {
        clearIncomingChatTyping()
        typingPulse?.cancel()
        typingPulse = null
        typingPulseThrottle.reset()
    }

    private fun beginDetailLoad(target: Destination): Long {
        detailLoad?.cancel()
        detailLoad = null
        detailLoadTarget = target
        return detailLoadFence.begin()
    }

    private fun invalidateDetailLoad() {
        val wasActive = detailLoad?.isActive == true
        detailLoadFence.invalidate()
        detailLoad?.cancel()
        detailLoad = null
        detailLoadTarget = null
        if (wasActive && _state.value.refreshing) {
            _state.value = _state.value.copy(refreshing = false)
        }
    }

    private suspend fun revokeContentPresentation(contentId: String) {
        closeSecureChat()
        presentationGeneration += 1
        val revokesCurrentDetail = _state.value.selectedContent?.id == contentId ||
            _state.value.selectedContent == null
        if (revokesCurrentDetail) invalidateDetailLoad()
        if (retainedContent?.id == contentId) retainedContent = null
        _state.value = _state.value.withContentPresentationRevoked(contentId).copy(
            error = localized("This Content was removed or your access changed."),
            offline = false,
        )
        withContext(NonCancellable) {
            try {
                val state = _state.value
                purgeAttachmentScopes { scope ->
                    scope.kind == StagedAttachmentKind.Content &&
                        scope.resourceId == contentId
                }
                purgePendingWrites { write ->
                        write.kind == PendingWriteKind.Comment &&
                        write.ownerId == contentId &&
                        write.belongsTo(
                            state.serverUrl,
                            state.resolvedAccountId,
                            state.memberId,
                        )
                }
            } finally {
                saveClosureSnapshotFailClosed()
            }
        }
    }

    private suspend fun revokeChatPresentation(chatId: String, ownerAccountId: String? = _state.value.resolvedAccountId) {
        val state = _state.value
        val account = ownerAccountId ?: return
        val target = ChatLocator(account, chatId)
        val routed = account == state.resolvedAccountId
        if (routed) {
            phoneRuntime.revokeChat(activeSession, chatId)
            phoneRuntime.signal()
        }
        closeSecureChat()
        presentationGeneration += 1
        val closedChat = state.selectedChat?.takeIf { it.locator(state.resolvedAccountId) == target }
            ?: state.chats.firstOrNull { it.locator(state.resolvedAccountId) == target }
        val pendingFence = currentPendingChatCreateFence()
        val revokesCurrentDetail = isSelectedChat(target) || state.selectedChat == null
        if (revokesCurrentDetail) {
            invalidateDetailLoad()
            detailEvents?.cancel()
            detailEvents = null
            leaveChatTypingScope()
        }
        _state.value = _state.value.withChatPresentationRevoked(chatId, account).copy(
            error = localized("This Chat is no longer available."),
            offline = false,
        )
        withContext(NonCancellable) {
            try {
                if (routed) purgeAttachmentScopes { scope ->
                    scope.kind == StagedAttachmentKind.Chat &&
                        scope.resourceId == chatId
                }
                purgePendingWrites { write ->
                        write.chatTarget == target &&
                        write.belongsTo(
                            state.serverUrl,
                            state.resolvedAccountId,
                            state.memberId,
                        )
                }
                if (routed && closedChat?.hasForeignMembers() != true) pendingChatCreates.discardMatching { pending ->
                    pending.belongsTo(pendingFence) &&
                        pending.matchesDefinitivelyClosedChat(
                            closedChat?.participantIds,
                        )
                }
            } finally {
                saveClosureSnapshotFailClosed()
            }
        }
    }

    private suspend fun revokeAccountPresentation() {
        closeSecureChat()
        phoneRuntime.installSession(null, null, null)
        presentationGeneration += 1
        invalidateDetailLoad()
        memberEvents?.cancel()
        detailEvents?.cancel()
        memberEvents = null
        detailEvents = null
        participantSearchController.reset()
        retainedContent = null
        leaveChatTypingScope()
        val revoked = _state.value.withAccountPresentationRevoked().copy(
            error = localized("Community access changed."),
        )
        commitParticipantSearchContext(revoked)
        _state.value = revoked
        withContext(NonCancellable) {
            try {
                purgeAttachmentScopes { true }
                purgeAllPendingMutations()
            } finally {
                saveClosureSnapshotFailClosed()
            }
        }
    }

    private fun applyContentMutation(committed: Content) {
        if (_state.value.selectedContent?.id != committed.id &&
            _state.value.contents.none { it.id == committed.id }) return
        retainedContent = committed
        _state.value = _state.value.copy(
            selectedContent = _state.value.selectedContent?.let {
                if (it.id == committed.id) committed else it
            },
            contents = _state.value.contents.map { summary ->
                if (summary.id != committed.id) summary else summary.copy(
                    title = committed.title,
                    labels = committed.labels,
                    systemLabels = committed.systemLabels,
                    author = committed.author,
                    createdAt = committed.createdAt,
                    updatedAt = committed.updatedAt,
                    views = committed.views,
                    attribution = committed.attribution,
                )
            },
            searchResults = _state.value.searchResults.filterNot {
                it.contentId == committed.id
            },
        )
    }

    private suspend fun handleRejectedChatMutation(
        failure: Exception,
        chatId: String,
        fence: PresentationAuthorityFence,
        session: OriginSession?,
    ) {
        if (!fence.acceptsSession(sessionAuthorizationGeneration) || failure !is ApiFailure) return
        if (failure.status == 401) {
            session?.let { expireSessionIfCurrent(it) }
            return
        }
        if (!failure.isDefinitivePresentationClosure) return
        when (recheckRejectedMutationTarget(
            expectedSessionGeneration = fence.sessionGeneration,
            currentSessionGeneration = { sessionAuthorizationGeneration },
            readTarget = { requireApi().chat(chatId); Unit },
        )) {
            RejectedMutationTargetState.DefinitivelyClosed -> revokeChatPresentation(chatId)
            RejectedMutationTargetState.Readable,
            RejectedMutationTargetState.Inconclusive,
            RejectedMutationTargetState.SessionChanged -> Unit
        }
    }

    private suspend fun handleRejectedContentMutation(
        failure: Exception,
        contentId: String,
        fence: PresentationAuthorityFence,
    ): Boolean {
        if (failure !is ApiFailure || !failure.isDefinitivePresentationClosure) {
            return false
        }
        when (recheckRejectedMutationTarget(
            expectedSessionGeneration = fence.sessionGeneration,
            currentSessionGeneration = { sessionAuthorizationGeneration },
            readTarget = { requireApi().content(contentId) },
        )) {
            RejectedMutationTargetState.DefinitivelyClosed ->
                revokeContentPresentation(contentId)
            RejectedMutationTargetState.Readable,
            RejectedMutationTargetState.Inconclusive -> {
                if (fence.accepts(
                        presentationGeneration,
                        sessionAuthorizationGeneration,
                    )) {
                    _state.value = _state.value.copy(
                        error = userMessage(failure),
                        offline = false,
                    )
                }
            }
            RejectedMutationTargetState.SessionChanged -> Unit
        }
        return true
    }

    private suspend fun resolveRejectedPendingMutation(
        write: PendingWrite,
        failure: ApiFailure,
        fence: PresentationAuthorityFence,
    ) {
        val result = recheckRejectedMutationTarget(
            expectedSessionGeneration = fence.sessionGeneration,
            currentSessionGeneration = { sessionAuthorizationGeneration },
            readTarget = {
                if (write.isChatWrite) {
                    requireApi().chat(write.ownerId, write.chatTarget?.ownerAccountId)
                } else {
                    requireApi().content(write.ownerId)
                }
            },
        )
        when (result) {
            RejectedMutationTargetState.DefinitivelyClosed -> {
                if (write.isChatWrite) {
                    revokeChatPresentation(write.ownerId, write.chatTarget?.ownerAccountId)
                } else {
                    revokeContentPresentation(write.ownerId)
                }
            }
            RejectedMutationTargetState.Readable,
            RejectedMutationTargetState.Inconclusive -> {
                if (!fence.acceptsSession(sessionAuthorizationGeneration)) return
                removePendingWritePresentation(write)
                purgePendingWrites { pending ->
                    pending.id == write.id
                }
                if (fence.accepts(
                        presentationGeneration,
                        sessionAuthorizationGeneration,
                    )) {
                    _state.value = _state.value.copy(
                        error = userMessage(failure),
                        offline = false,
                    )
                    saveSnapshot()
                }
            }
            RejectedMutationTargetState.SessionChanged -> Unit
        }
    }

    private fun removePendingWritePresentation(write: PendingWrite) {
        if (write.kind == PendingWriteKind.Comment) {
            _state.value = _state.value.copy(
                comments = _state.value.comments.filterNot { it.id == write.id },
            )
        } else if (isSelectedChat(write.chatTarget)) {
            _state.value = _state.value.copy(
                messages = _state.value.messages.filterNot { it.id == write.id }
                    .map { if (it.id == write.sipMessageId) it.copy(pending = false, failed = false) else it },
            )
        }
    }

    private fun restartEventObservation() {
        leaveChatTypingScope()
        memberEvents?.cancel()
        detailEvents?.cancel()
        memberEvents = null
        detailEvents = null
        if (!foreground || api == null) return
        val observedSession = activeSession
        _state.value.memberId?.let { memberId ->
            memberEvents = observeEvents(
                sessionGeneration = sessionAuthorizationGeneration,
                memberId = memberId,
            ) { type ->
                if (type == "ready" || type == "reset" || type == "phone-call") phoneRuntime.signal()
                if (type == "ready" || type == "reset" || type == "call") callSignals.value += 1
                if (type in setOf("ready", "reset", "call", "phone-call", "phone-text", "phone-fax", "phone-line"))
                    phoneHistorySignals.value += 1
                if (type == "authentication-expired") {
                    observedSession?.let { expireSessionIfCurrent(it) }
                } else if (type == "access-revoked" || type == "resource-unavailable") {
                    revokeAccountPresentation()
                    memberEvents?.cancel()
                } else if (type != "retry" && type != "phone-call") {
                    refreshActivity()
                    refreshChats()
                    if (type == "connection") refreshMemberConnectionState()
                }
            }
        }
        _state.value.selectedContent?.id?.let { contentId ->
            detailEvents = observeEvents(
                sessionGeneration = sessionAuthorizationGeneration,
                contentId = contentId,
            ) { type ->
                if (type == "access-revoked" || type == "resource-unavailable") {
                    revokeContentPresentation(contentId)
                    detailEvents?.cancel()
                } else if (type != "retry") {
                    reconcileContent(contentId)
                }
            }
        } ?: _state.value.selectedChat?.takeUnless(Chat::importedHistory)
            ?.locator(_state.value.resolvedAccountId)?.let { target ->
                detailEvents = observeEvents(
                    sessionGeneration = sessionAuthorizationGeneration,
                    chat = target,
                ) { type ->
                    if (!isSelectedChat(target)) return@observeEvents
                    when (chatForegroundAction(type)) {
                        ChatForegroundAction.ShowTyping -> showChatTyping(target)
                        ChatForegroundAction.ClearTypingAndReconcile -> {
                            clearIncomingChatTyping()
                            reconcileChat(target)
                        }
                        ChatForegroundAction.Reconcile -> reconcileChat(target)
                        ChatForegroundAction.RevokeAccess ->
                            revokeChatPresentation(target.chatId, target.ownerAccountId)
                        ChatForegroundAction.ExpireSession ->
                            observedSession?.let { expireSessionIfCurrent(it) }
                        ChatForegroundAction.Ignore -> Unit
                    }
                }
            }
    }

    private fun observeEvents(
        sessionGeneration: Long,
        contentId: String? = null,
        chat: ChatLocator? = null,
        memberId: String? = null,
        receive: suspend (String) -> Unit,
    ) = viewModelScope.launch {
        var cursor: String? = null
        var failures = 0
        while (foreground) {
            if (sessionGeneration != sessionAuthorizationGeneration) return@launch
            try {
                requireApi().foregroundEvents(contentId, chat?.chatId, memberId, cursor, chat?.ownerAccountId) { signal ->
                    if (sessionGeneration != sessionAuthorizationGeneration) return@foregroundEvents
                    cursor = signal.cursor ?: cursor
                    withContext(Dispatchers.Main.immediate) {
                        if (sessionGeneration != sessionAuthorizationGeneration) return@withContext
                        receive(signal.type)
                    }
                    failures = 0
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: ApiFailure) {
                if (sessionGeneration != sessionAuthorizationGeneration) return@launch
                if (failure.status == 401) return@launch
                if (failure.isDefinitivePresentationClosure) {
                    receive(
                        if (failure.status == 404) "resource-unavailable"
                        else "access-revoked",
                    )
                    return@launch
                }
                failures = (failures + 1).coerceAtMost(5)
            } catch (_: Exception) {
                if (sessionGeneration != sessionAuthorizationGeneration) return@launch
                failures = (failures + 1).coerceAtMost(5)
            }
            delay((1L shl failures).coerceAtMost(10) * 1_000L)
        }
    }

    private suspend fun reconcileContent(contentId: String) {
        if (_state.value.selectedContent?.id != contentId) return
        val fence = presentationAuthorityFence()
        val client = requireApi()
        val content = client.content(contentId)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
        val capabilities = client.contentCapabilities(contentId)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
        val page = client.comments(contentId)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
            _state.value.selectedContent?.id != contentId) return
        retainedContent = content
        _state.value = _state.value.copy(
            selectedContent = content,
            contentCapabilities = capabilities,
            comments = mergePendingComments(
                contentId, page.items.asReversed().filter(::isVisibleAuthor)),
            commentNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }

    private suspend fun reconcileChat(target: ChatLocator) {
        if (!isSelectedChat(target)) return
        val owner = communicationOwner() ?: return
        val fence = presentationAuthorityFence()
        val client = requireApi()
        val chat = client.chat(target.chatId, target.ownerAccountId)
        require(owner in chat.participantIdentities)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) || !isSelectedChat(target)) return
        val page = client.messages(target.chatId, ownerAccountId = target.ownerAccountId)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) || !isSelectedChat(target)) return
        val visible = page.items.asReversed().filter {
            it.authorAccountId != null && it.authorAccountId != owner.accountId || isVisibleAuthor(it)
        }
        _state.value = _state.value.copy(
            selectedChat = chat,
            messages = mergePendingMessages(target, visible),
            messageNextOffset = page.nextOffset,
        )
        saveSnapshot()
    }

    private suspend fun expireSessionIfCurrent(rejectedSession: OriginSession) {
        withContext(NonCancellable + Dispatchers.Main.immediate) {
            if (activeSession != rejectedSession) {
                withContext(Dispatchers.IO) { settings.clearSessionIfMatches(rejectedSession.origin, rejectedSession.token) }
            }
            expireExactSession(rejectedSession, { activeSession }) {
                expireSession(rejectedSession)
            }
        }
    }

    private suspend fun expireSession(rejectedSession: OriginSession) {
        if (activeSession != rejectedSession) return
        val authorityState = _state.value
        val authorityGeneration = sessionAuthorizationGeneration
        val chatCreateFence = currentPendingChatCreateFence()
        participantSearchController.reset()
        val expired = authorityState.withAccountPresentationRevoked().copy(
            error = localized("Sign in again to continue."),
        )
        val expiredConnectAttempt = commitUnauthenticatedPresentation(expired)
        val expiredGeneration = sessionAuthorizationGeneration
        withContext(NonCancellable) {
            try {
                purgeAttachmentScopes { scope ->
                    scope.sessionGeneration == authorityGeneration &&
                        scope.communityOrigin == authorityState.serverUrl &&
                        scope.accountId == authorityState.resolvedAccountId &&
                        scope.memberId == authorityState.memberId
                }
                purgePendingWrites { pending ->
                    pending.belongsTo(
                        authorityState.serverUrl,
                        authorityState.resolvedAccountId,
                        authorityState.memberId,
                    )
                }
                if (chatCreateFence != null) {
                    pendingChatCreates.discardMatching {
                        it.belongsTo(chatCreateFence)
                    }
                }
                withContext(Dispatchers.IO) {
                    settings.clearSessionIfMatches(
                        rejectedSession.origin,
                        rejectedSession.token,
                    )
                }
            } finally {
                try {
                    if (activeSession == null &&
                        sessionAuthorizationGeneration == expiredGeneration) {
                        saveClosureSnapshotFailClosed()
                    }
                } finally {
                    latestConnectAttemptFence.runIfCurrent(expiredConnectAttempt) {
                        if (activeSession == null &&
                            sessionAuthorizationGeneration == expiredGeneration) {
                            _state.value = _state.value.copy(busy = false, refreshing = false)
                        }
                    }
                }
            }
        }
    }

    private fun PendingWrite.comment(failed: Boolean) = Comment(
        id, body, emptyList(), parentId, Author(null, localized("You")),
        null, null, assetIds, pending = !failed, failed = failed,
    )

    private fun PendingWrite.message(failed: Boolean) = Message(
        sipMessageId ?: id, authorMemberId, body, null, null, assetIds,
        pending = !failed, failed = failed, authorAccountId = accountId,
        sip = sipRecipient?.let { MessageSip(localized("Calling account"), it, "outgoing", "unconfirmed", body) },
    )

    private fun mergePendingComments(
        ownerId: String,
        remote: List<Comment>,
        memberId: String? = _state.value.memberId,
        communityOrigin: String = _state.value.serverUrl,
        accountId: String? = _state.value.resolvedAccountId,
    ): List<Comment> = remote + outbox.values
        .filter {
                it.kind == PendingWriteKind.Comment && it.ownerId == ownerId &&
                it.belongsTo(communityOrigin, accountId, memberId) &&
                remote.none { item -> item.id == it.id }
        }
        .map { it.comment(failed = it.id !in delivering) }

    private fun mergePendingMessages(
        target: ChatLocator,
        remote: List<Message>,
        memberId: String? = _state.value.memberId,
        communityOrigin: String = _state.value.serverUrl,
        accountId: String? = _state.value.resolvedAccountId,
    ): List<Message> = remote.map { message ->
        val pending = outbox.values.firstOrNull { it.sipRecipient != null && it.chatTarget == target &&
            it.belongsTo(communityOrigin, accountId, memberId) && it.matchesMessage(message.id) }
        if (pending != null && message.sip?.status == "unconfirmed")
            message.copy(pending = pending.id in delivering, failed = pending.id !in delivering) else message
    } + outbox.values
        .filter {
                it.chatTarget == target &&
                it.belongsTo(communityOrigin, accountId, memberId) &&
                remote.none { item -> it.matchesMessage(item.id) }
        }
        .map { it.message(failed = it.id !in delivering) }

    private fun markPending(write: PendingWrite, failed: Boolean) {
        if (write.kind == PendingWriteKind.Comment)
            _state.value = _state.value.copy(comments = _state.value.comments.map {
                if (it.id == write.id) write.comment(failed) else it
            })
        else if (isSelectedChat(write.chatTarget))
            _state.value = _state.value.copy(messages = _state.value.messages.map {
                if (write.matchesMessage(it.id)) {
                    if (it.sip != null) it.copy(pending = !failed, failed = failed) else write.message(failed)
                } else it
            })
    }

    private suspend fun enqueueAndDeliver(
        write: PendingWrite,
        fence: PresentationAuthorityFence,
        attachmentScope: StagedAttachmentScope? = null,
    ) {
        if (!admitPendingWrite(write, fence, attachmentScope)) return
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
            outbox[write.id] != write) {
            delivering -= write.id
            return
        }
        if (write.kind == PendingWriteKind.Comment) {
            if (_state.value.selectedContent?.id == write.ownerId) {
                _state.value = _state.value.copy(
                    comments = _state.value.comments +
                        write.comment(failed = false),
                )
            }
        } else if (isSelectedChat(write.chatTarget)) {
            _state.value = _state.value.copy(
                messages = _state.value.messages +
                    write.message(failed = false),
            )
        }
        deliverPending(write, fence)
    }

    private suspend fun admitPendingWrite(
        write: PendingWrite,
        fence: PresentationAuthorityFence,
        attachmentScope: StagedAttachmentScope?,
    ): Boolean = try {
        attachmentOwnershipMutex.withLock {
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
                !write.belongsTo(
                    _state.value.serverUrl,
                    _state.value.resolvedAccountId,
                    _state.value.memberId,
                )) {
                if (attachmentScope != null) {
                    discardStagedAttachmentsLocked { value ->
                        value.scope == attachmentScope
                    }
                } else {
                    cleanupUnownedPendingAssetsOrQuarantineLocked(
                        write.attachmentUris,
                    )
                }
                return@withLock false
            }
            if (outbox.size >= MaximumPendingWrites || outbox.values.any { it.conflictsWithSipSubmission(write) }) {
                _state.value = _state.value.copy(
                    error = localized("Send or discard an earlier failed item first."),
                )
                return@withLock false
            }
            if (attachmentScope != null) {
                val staged = stagedAttachments.values
                    .filter { it.scope == attachmentScope }
                if (!acceptsAttachmentScope(attachmentScope) ||
                    staged.map(StagedAttachment::uri).toSet() !=
                        write.attachmentUris.toSet() ||
                    staged.map(StagedAttachment::id).toSet() !=
                        write.attachmentUploadKeys.toSet()) {
                    _state.value = _state.value.copy(
                        error = localized("Attachments changed before this item could be saved. Try again."),
                    )
                    return@withLock false
                }
            }
            outbox[write.id] = write
            delivering += write.id
            try {
                if (attachmentScope == null) persistOutbox()
                else persistOutboxTransferring(attachmentScope)
            } catch (_: Exception) {
                outbox.remove(write.id)
                delivering -= write.id
                if (attachmentScope == null) {
                    cleanupUnownedPendingAssetsOrQuarantineLocked(
                        write.attachmentUris,
                    )
                }
                if (fence.accepts(
                        presentationGeneration,
                        sessionAuthorizationGeneration,
                    )) {
                    _state.value = _state.value.copy(
                        error = localized("Couldn’t save this item for retry. Please try again."),
                    )
                }
                return@withLock false
            }
            if (attachmentScope != null) {
                invalidateAttachmentScope(attachmentScope)
                stagedAttachments.values.filter { it.scope == attachmentScope }
                    .map(StagedAttachment::id)
                    .forEach(stagedAttachments::remove)
            }
            true
        }
    } catch (_: UnsafePendingAssetCleanupException) {
        invalidateSessionForUnsafeRetryPersistence()
        false
    }

    private suspend fun deliverPending(
        original: PendingWrite,
        fence: PresentationAuthorityFence,
    ) {
        try {
            var write = outbox[original.id] ?: return
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
                !write.belongsTo(
                    _state.value.serverUrl,
                    _state.value.resolvedAccountId,
                    _state.value.memberId,
                )) {
                delivering -= write.id
                return
            }
            if (write.isRetiredPrivateText || priorPrivateDirect(write)) {
                if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
                delivering -= write.id
                markPending(write, failed = true)
                return
            }

            for (index in write.assetIds.size until write.attachmentUris.size) {
                if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
                    outbox[write.id] != write ||
                    !write.belongsTo(
                        _state.value.serverUrl,
                        _state.value.resolvedAccountId,
                        _state.value.memberId,
                    )) {
                    delivering -= write.id
                    return
                }
                val owner = if (write.kind == PendingWriteKind.Comment)
                    mapOf("content_id" to write.ownerId)
                else mapOf("chat_id" to write.ownerId)
                val uploaded = upload(
                    Uri.parse(write.attachmentUris[index]),
                    owner,
                    attachToParent = false,
                    idempotencyKey = write.attachmentUploadKeys[index],
                )
                if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
                    outbox[write.id] != write) {
                    delivering -= write.id
                    return
                }
                write = write.copy(assetIds = write.assetIds + uploaded.id)
                outbox[write.id] = write
                persistOutbox()
                if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
                    outbox[write.id] != write) {
                    delivering -= write.id
                    return
                }
                markPending(write, failed = false)
            }
            if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
                outbox[write.id] != write ||
                !write.belongsTo(
                    _state.value.serverUrl,
                    _state.value.resolvedAccountId,
                    _state.value.memberId,
                )) {
                delivering -= write.id
                return
            }
            var published = false
            if (write.kind == PendingWriteKind.Comment) {
                val saved = requireApi().putComment(
                    write.ownerId, write.id, write.body, write.parentId,
                    write.assetIds,
                )
                if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                    _state.value = _state.value.copy(comments = _state.value.comments.map {
                        if (it.id == write.id) saved else it
                    })
                    published = true
                }
            } else {
                val client = requireApi()
                val saved = if (write.kind == PendingWriteKind.SipMessage) client.sendSipMessage(
                    write.ownerId, write.id, requireNotNull(write.sipRecipient), write.body,
                ) else client.sendQualifiedMessage(
                    requireNotNull(write.chatTarget), MemberIdentity(write.accountId, write.authorMemberId),
                    write.id, write.body, write.assetIds,
                )
                if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                    val unconfirmed = write.retainsSipRetry(saved)
                    if (write.sipRecipient != null && outbox[write.id] != write) return
                    if (unconfirmed && outbox[write.id] == write) {
                        write = write.copy(sipMessageId = saved.id)
                        outbox[write.id] = write
                        persistOutbox()
                        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) return
                    }
                    if (write.sipRecipient == null && isSelectedChat(write.chatTarget)) {
                        _state.value = _state.value.copy(messages = (_state.value.messages.map {
                            if (it.id == write.id) saved else it
                        } + saved).distinctBy(Message::id))
                    } else if (write.sipRecipient != null && isSelectedChat(write.chatTarget))
                        _state.value = _state.value.copy(messages = _state.value.messages
                            .filterNot { write.matchesMessage(it.id) || it.id == saved.id } + saved.copy(failed = unconfirmed))
                    published = true
                    if (unconfirmed) { delivering -= write.id; saveSnapshot(); return }
                }
            }
            val completedOwnedWrite = outbox[write.id] == write
            delivering -= write.id
            if (completedOwnedWrite) {
                outbox.remove(write.id)
                if (!cleanupPendingAssetsWithoutOwners(write.attachmentUris).succeeded) {
                    // The persisted outbox remains the cleanup owner. Refuse
                    // its credential so the committed mutation cannot flush
                    // again merely because local resource cleanup failed.
                    outbox[write.id] = write
                    invalidateSessionForUnsafeRetryPersistence()
                    return
                }
                try {
                    persistOutbox()
                } catch (_: Exception) {
                    // The old durable retry may still exist even though its
                    // attachment was cleaned. Quarantine prevents replay.
                    invalidateSessionForUnsafeRetryPersistence()
                    return
                }
            }
            if (published) saveSnapshot()
        } catch (cancelled: CancellationException) {
            delivering -= original.id
            throw cancelled
        } catch (failure: Exception) {
            delivering -= original.id
            if (fence.acceptsSession(sessionAuthorizationGeneration) &&
                failure is ApiFailure &&
                failure.isDefinitivePresentationClosure) {
                resolveRejectedPendingMutation(original, failure, fence)
            } else if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
                outbox[original.id]?.let { markPending(it, failed = true) }
                _state.value = _state.value.copy(
                    error = userMessage(failure) + " Tap Retry when you’re ready.",
                    offline = true,
                )
                saveSnapshot()
            }
        }
    }

    private suspend fun priorPrivateDirect(write: PendingWrite): Boolean {
        if (write.kind != PendingWriteKind.Message) return false
        val owner = MemberIdentity(write.accountId, write.authorMemberId)
        val target = checkNotNull(write.chatTarget)
        val state = _state.value
        val current = state.selectedChat?.takeIf { it.locator(owner.accountId) == target }
            ?: state.chats.firstOrNull { it.locator(owner.accountId) == target }
            ?: requireApi().chat(target.chatId, target.ownerAccountId)
        return current.isFormerPersonalDirectFor(owner)
    }

    private fun flushOutbox() {
        if (outboxFlush?.isActive == true) return
        outboxFlush = viewModelScope.launch {
            for (write in outbox.values.toList()) {
                if (!write.allowsAutomaticDelivery || write.isRetiredPrivateText || write.id !in outbox ||
                    !write.belongsTo(
                        _state.value.serverUrl,
                        _state.value.resolvedAccountId,
                        _state.value.memberId,
                    )) continue
                markPending(write, failed = false)
                delivering += write.id
                deliverPending(write, presentationAuthorityFence())
            }
        }
    }

    private fun currentPendingChatCreateFence(): PendingChatCreateFence? {
        val state = _state.value
        val accountId = state.resolvedAccountId ?: return null
        val memberId = state.memberId ?: return null
        if (state.serverUrl.isEmpty()) return null
        return PendingChatCreateFence(state.serverUrl, accountId, memberId)
    }

    private suspend fun deliverPendingChatCreate(
        pending: PendingChatCreate,
        navigate: Boolean,
        done: ((Chat) -> Unit)? = null,
    ) {
        val presentationFence = presentationAuthorityFence()
        if (!pendingChatCreates.containsExact(pending) ||
            !pending.belongsTo(currentPendingChatCreateFence())) return

        val saved = try {
            requireApi().createChat(
                pending.id, pending.participantIds, pending.title,
            )
        } catch (failure: ApiFailure) {
            if (failure.isDefinitivePresentationClosure) {
                // A rejected durable create must not become a later retry
                // after this authorization context has closed. This does not
                // infer wider Account closure from a Chat-shaped request.
                pendingChatCreates.remove(pending)
            }
            throw failure
        }
        check(exactChatCreateResponse(pending, saved)) {
            localized("Basstok returned a different Chat than the saved request.")
        }
        if (!pendingChatCreates.remove(pending)) return
        if (!pending.belongsTo(currentPendingChatCreateFence()) ||
            !presentationFence.accepts(
                presentationGeneration,
                sessionAuthorizationGeneration,
            )) return

        _state.value = _state.value.copy(
            chats = listOf(saved) + _state.value.chats.filterNot { it.id == saved.id },
            offline = false,
        )
        saveSnapshot()
        // A direct create may return the existing Chat. Use ordinary Chat
        // entry so its history, Assets and Connections are loaded as well.
        if (navigate && pending.belongsTo(currentPendingChatCreateFence()) &&
            presentationFence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            openChat(saved.id, done = done)
        }
    }

    private fun flushPendingChatCreates() {
        val fence = currentPendingChatCreateFence() ?: return
        if (pendingChatCreateFlush?.isActive == true) return
        pendingChatCreateFlush = viewModelScope.launch {
            try {
                for (pending in pendingChatCreates.eligible(fence)) {
                    if (!pendingChatCreates.beginDelivery(pending)) continue
                    try {
                        deliverPendingChatCreate(pending, navigate = false)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (failure: Exception) {
                        if (pending.belongsTo(currentPendingChatCreateFence())) {
                            _state.value = _state.value.copy(
                                error = userMessage(failure),
                            )
                        }
                    } finally {
                        pendingChatCreates.finishDelivery(pending)
                    }
                }
            } finally {
                pendingChatCreateFlush = null
            }
        }
    }

    private fun restorePendingChatCreates(): List<PendingChatCreate> =
        decodePendingChatCreates(
            snapshot.getString("pending_chat_creates", "[]").orEmpty(),
        )

    private suspend fun preparePersistedPendingChatCreate(
        fence: PendingChatCreateFence,
        participants: List<String>,
        title: String?,
    ): PendingChatCreate = pendingChatCreates.prepare(
        fence = fence,
        selectedParticipantIds = participants,
        title = title,
        createId = { UUID.randomUUID().toString() },
    )

    private suspend fun clearPendingChatCreates(): Boolean {
        pendingChatCreateFlush?.cancel()
        pendingChatCreateFlush = null
        return pendingChatCreates.clear() != RetryStatePersistenceResult.Unrecoverable
    }

    private suspend fun writePendingChatCreates(encoded: String) =
        withContext(Dispatchers.IO) {
            check(
                snapshot.edit()
                    .putString("pending_chat_creates", encoded)
                    .commit(),
            ) { localized("Couldn’t persist saved Chat creation state.") }
        }

    private suspend fun discardPersistedPendingChatCreates() =
        withContext(Dispatchers.IO) {
            check(
                snapshot.edit()
                    .remove("pending_chat_creates")
                    .commit(),
            ) { localized("Couldn’t discard saved Chat creation state.") }
        }

    private fun restoreOutbox(): Map<String, PendingWrite> =
        decodePendingWrites(snapshot.getString("outbox", "[]").orEmpty())

    private fun restoreStagedAttachments(): List<StagedAttachment>? =
        decodeStagedAttachmentsOrNull(
            snapshot.getString("staged_attachments", "[]").orEmpty(),
        )

    private suspend fun persistStagedAttachments(
        values: Collection<StagedAttachment> = stagedAttachments.values,
    ) {
        val encoded = encodeStagedAttachments(values)
        withContext(Dispatchers.IO) {
            check(
                snapshot.edit()
                    .putString("staged_attachments", encoded)
                    .commit(),
            ) { localized("Couldn’t persist staged attachment ownership.") }
        }
    }

    private suspend fun retainDocumentUris(values: Collection<StagedAttachment>) {
        val application = getApplication<Application>()
        val authority = "${application.packageName}.files"
        val pendingDirectory = pendingAssetDirectory(application.filesDir)
        withContext(Dispatchers.IO) {
            val canonicalPendingDirectory = runCatching {
                pendingDirectory.canonicalFile
            }.getOrNull() ?: error(localized("The pending attachment directory is unavailable."))
            values.forEach { value ->
                val uri = Uri.parse(value.uri)
                when {
                    uri.authority == authority -> {
                        val file = uri.lastPathSegment
                            ?.let { File(pendingDirectory, it) }
                            ?.let { runCatching { it.canonicalFile }.getOrNull() }
                        check(
                            file != null && file.parentFile == canonicalPendingDirectory &&
                                file.isFile,
                        ) { localized("The pending captured attachment is unavailable.") }
                    }
                    uri.scheme == "content" -> {
                        application.contentResolver.takePersistableUriPermission(
                            uri,
                            Intent.FLAG_GRANT_READ_URI_PERMISSION,
                        )
                    }
                    else -> error(localized("The selected attachment URI is unsupported."))
                }
            }
        }
    }

    private suspend fun discardStagedAttachments(
        matches: (StagedAttachment) -> Boolean,
    ): Boolean = attachmentOwnershipMutex.withLock {
        discardStagedAttachmentsLocked(matches)
    }

    private suspend fun discardStagedAttachmentsLocked(
        matches: (StagedAttachment) -> Boolean,
    ): Boolean {
        val removed = stagedAttachments.values.filter(matches)
        if (removed.isEmpty()) return true
        // Prove resource cleanup before dropping the durable registry owner.
        // A failed delete/release leaves the entry eligible for exact cleanup
        // on relaunch, but never eligible for a mutation once its scope closes.
        val remaining = stagedAttachments.values.filterNot(matches)
        if (!discardDurableCleanupOwnerFailClosed(
                cleanup = {
                    cleanupPendingAssetsWithoutOwnersLocked(
                        uris = removed.map(StagedAttachment::uri),
                        remainingStagedAttachments = remaining,
                    ).succeeded
                },
                discardOwner = { persistStagedAttachments(remaining) },
            )) {
            return false
        }
        removed.forEach { stagedAttachments.remove(it.id) }
        return true
    }

    private suspend fun purgeAttachmentScopes(
        matches: (StagedAttachmentScope) -> Boolean,
    ): Boolean {
        activeAttachmentScopes.removeAll(matches)
        stagedAttachmentOperationFence.invalidateMatching(matches)
        return discardStagedAttachments { matches(it.scope) }
    }

    private suspend fun persistOutbox() {
        writePersistedOutbox(encodePendingWrites(outbox.values))
    }

    private suspend fun persistOutboxTransferring(
        scope: StagedAttachmentScope,
    ) {
        val remainingStaged = stagedAttachments.values.filterNot { it.scope == scope }
        val encodedOutbox = encodePendingWrites(outbox.values)
        val generation = outboxSnapshotGeneration.incrementAndGet()
        withContext(Dispatchers.IO) {
            outboxWriteFence.commit(generation) {
                check(
                    snapshot.edit()
                        .putString("outbox", encodedOutbox)
                        .putString(
                            "staged_attachments",
                            encodeStagedAttachments(remainingStaged),
                        )
                        .commit(),
                ) { localized("Couldn’t transfer staged attachments into saved retry state.") }
            }
        }
    }

    private suspend fun writePersistedOutbox(encoded: String) {
        val generation = outboxSnapshotGeneration.incrementAndGet()
        withContext(Dispatchers.IO) {
            outboxWriteFence.commit(generation) {
                check(
                    snapshot.edit()
                        .putString("outbox", encoded)
                        .commit(),
                )
            }
        }
    }

    private suspend fun discardPersistedOutbox() {
        val generation = outboxSnapshotGeneration.incrementAndGet()
        withContext(Dispatchers.IO) {
            outboxWriteFence.commit(generation) {
                check(snapshot.edit().remove("outbox").commit()) {
                    localized("Couldn’t discard saved retry state.")
                }
            }
        }
    }

    private suspend fun purgePendingWrites(
        matches: (PendingWrite) -> Boolean,
    ): Boolean {
        val removed = outbox.removeMatchingPendingWrites(matches)
        removed.forEach { write ->
            delivering -= write.id
        }
        if (!cleanupPendingAssetsWithoutOwners(
                removed.flatMap(PendingWrite::attachmentUris),
            ).succeeded) {
            // Keep the still-persisted outbox as the durable cleanup owner,
            // but make its credential unusable so it can never flush.
            invalidateSessionForUnsafeRetryPersistence()
            return false
        }
        var abandoned = emptyList<PendingWrite>()
        var durablyRemoved = true
        when (replaceRetryStateFailClosed(
            replacement = encodePendingWrites(outbox.values),
            replace = ::writePersistedOutbox,
            discardAll = ::discardPersistedOutbox,
        )) {
            RetryStatePersistenceResult.Replaced -> Unit
            RetryStatePersistenceResult.DiscardedAll -> {
                abandoned = outbox.values.toList()
                outbox.clear()
                delivering.clear()
            }
            RetryStatePersistenceResult.Unrecoverable -> {
                abandoned = outbox.values.toList()
                outbox.clear()
                delivering.clear()
                durablyRemoved = false
            }
        }
        if (!cleanupPendingAssetsWithoutOwners(
                abandoned.flatMap(PendingWrite::attachmentUris),
            ).succeeded) {
            durablyRemoved = false
        }
        if (!durablyRemoved) {
            invalidateSessionForUnsafeRetryPersistence()
        }
        return durablyRemoved
    }

    private suspend fun purgeAllPendingMutations() {
        var outboxRemoved = false
        var chatCreatesRemoved = false
        try {
            outboxRemoved = purgePendingWrites { true }
        } finally {
            chatCreatesRemoved = clearPendingChatCreates()
        }
        if (outboxRemoved && chatCreatesRemoved) {
            withContext(Dispatchers.IO) {
                if (settings.unsafeRetryStateQuarantined()) {
                    try {
                        // Prove both retry stores and the stale encrypted
                        // session reference are gone before lifting the
                        // Keystore-backed startup refusal marker.
                        settings.clearAllSessions()
                        settings.clearUnsafeRetryStateQuarantine()
                    } catch (_: Exception) {
                        // Retaining the marker is the safe retryable outcome.
                    }
                }
            }
        }
    }

    private suspend fun invalidateSessionForUnsafeRetryPersistence() {
        presentationGeneration += 1
        invalidateDetailLoad()
        memberEvents?.cancel()
        detailEvents?.cancel()
        memberEvents = null
        detailEvents = null
        participantSearchController.reset()
        retainedContent = null
        leaveChatTypingScope()
        purgeAttachmentScopes { true }
        outbox.clear()
        delivering.clear()
        pendingChatCreates.forget()
        val revoked = _state.value.withAccountPresentationRevoked().copy(
            error = localized("Saved retry state couldn’t be removed safely. Sign in again."),
        )
        commitActiveSession(null, revoked)
        _state.value = revoked
        withContext(Dispatchers.IO) {
            invalidateSessionCredentialFailClosed(
                invalidateCredential = {
                    settings.quarantineSessionForUnsafeRetryState()
                },
                clearSessionReference = { settings.clearAllSessions() },
            )
        }
        // The authorization credential is already unusable. Snapshot cleanup
        // remains best effort because another local filesystem failure must
        // not undo that terminal security boundary.
        try {
            saveSnapshot()
        } catch (_: Exception) {
            // The revoked credential is the durable fail-closed boundary.
        }
    }

    private fun mergePendingSnapshot(
        restored: AppState,
        serverUrl: String,
    ): AppState = restored.copy(
        comments = restored.selectedContent?.let {
            mergePendingComments(
                it.id, restored.comments, restored.memberId,
                communityOrigin = serverUrl,
                accountId = restored.resolvedAccountId,
            )
        }.orEmpty(),
        messages = restored.selectedChat?.locator(restored.resolvedAccountId)?.let { target ->
            mergePendingMessages(
                target, restored.messages, restored.memberId,
                communityOrigin = serverUrl,
                accountId = restored.resolvedAccountId,
            )
        }.orEmpty(),
    )

    private suspend fun saveSnapshot() {
        val state = _state.value
        val accountId = state.resolvedAccountId ?: return
        val generation = snapshotGeneration.incrementAndGet()
        withContext(Dispatchers.IO) {
            snapshotWriteFence.commit(generation) {
                val value = state.disposableSnapshotJson(accountId)
                check(snapshot.edit().putString("value", value.toString()).commit())
            }
        }
    }

    private suspend fun discardDisposableSnapshotValue() {
        val generation = snapshotGeneration.incrementAndGet()
        withContext(Dispatchers.IO) {
            snapshotWriteFence.commit(generation) {
                check(snapshot.edit().remove("value").commit()) {
                    localized("Couldn’t discard closed presentation state.")
                }
            }
        }
    }

    private suspend fun saveClosureSnapshotFailClosed() {
        if (_state.value.resolvedAccountId == null) {
            try {
                discardDisposableSnapshotValue()
            } catch (_: Exception) {
                invalidateSessionForUnsafeRetryPersistence()
            }
            return
        }
        try {
            saveSnapshot()
        } catch (_: Exception) {
            try {
                discardDisposableSnapshotValue()
            } catch (_: Exception) {
                // If neither replacement nor deletion can be proven, the
                // independent Keystore marker prevents this snapshot and all
                // retry bytes from becoming authenticated after relaunch.
                invalidateSessionForUnsafeRetryPersistence()
            }
        }
    }

    private suspend fun clearDisposableSnapshot() {
        val generation = snapshotGeneration.incrementAndGet()
        withContext(Dispatchers.IO) {
            snapshotWriteFence.commit(generation) {
                check(snapshot.edit().clear().commit())
            }
        }
    }

    private suspend fun upload(
        uri: Uri,
        owner: Map<String, String>,
        attachToParent: Boolean,
        idempotencyKey: String? = null,
    ): Asset {
        val fence = presentationAuthorityFence()
        val resolver = getApplication<Application>().contentResolver
        val name = uri.lastPathSegment?.substringAfterLast('/')?.take(180)?.ifBlank { "Attachment" } ?: "Attachment"
        val type = resolver.getType(uri) ?: "application/octet-stream"
        val saved = requireApi().uploadMultipartAsset(
            idempotencyKey ?: UUID.randomUUID().toString(),
            owner,
            attachToParent,
            name,
            type,
        ) {
            requireNotNull(resolver.openInputStream(uri))
        }
        if (fence.accepts(presentationGeneration, sessionAuthorizationGeneration)) {
            _state.value = _state.value.copy(assets = _state.value.assets + (saved.id to saved))
        }
        return saved
    }
    private suspend fun hydrateAssets(ids: List<String>): Map<String, Asset> = buildMap {
        ids.take(100).forEach { id ->
            _state.value.assets[id]?.let { put(id, it) }
                ?: runCatching { requireApi().asset(id) }.getOrNull()?.let { put(id, it) }
        }
    }

    private suspend fun loadChatMemberConnections(chat: Chat): List<MemberConnection> {
        val currentMemberId = requireNotNull(_state.value.memberId)
        check(currentMemberId in chat.participantIds) {
            localized("The signed-in Member does not participate in this Chat.")
        }
        val result = chat.participantIds.distinct()
            .filter { it != currentMemberId }
            .mapNotNull { otherMemberId ->
                requireApi().memberConnection(otherMemberId)?.also { connection ->
                    val account = requireNotNull(chat.ownerAccountId)
                    check(connection.involves(MemberIdentity(account, currentMemberId), MemberIdentity(account, otherMemberId))) {
                        localized("Basstok returned a mismatched Member Connection.")
                    }
                }
            }
        check(_state.value.memberId == currentMemberId) {
            localized("The signed-in Member changed while Connections loaded.")
        }
        return result
    }

    private fun refreshMemberConnectionState() = launch(refresh = true) {
        val fence = presentationAuthorityFence()
        val chat = _state.value.selectedChat ?: return@launch
        _state.value = _state.value.copy(
            memberConnections = emptyList(),
            memberConnectionsLoaded = false,
        )
        val connections = loadChatMemberConnections(chat)
        if (!fence.accepts(presentationGeneration, sessionAuthorizationGeneration) ||
            _state.value.selectedChat?.id != chat.id) return@launch
        _state.value = _state.value.copy(
            memberConnections = connections,
            memberConnectionsLoaded = true,
        )
    }

    private fun replaceMemberConnection(connection: MemberConnection) {
        val memberId = requireNotNull(_state.value.memberId)
        val otherMemberId = when (memberId) {
            connection.requesterMemberId -> connection.recipientMemberId
            connection.recipientMemberId -> connection.requesterMemberId
            else -> error(localized("Basstok returned an unrelated Member Connection."))
        }
        _state.value = _state.value.copy(
            memberConnections = _state.value.memberConnections
                .filterNot { it.involves(memberId, otherMemberId) } + connection,
        )
    }

    private suspend fun cleanupPendingAssetsWithoutOwners(
        uris: Collection<String>,
        remainingStagedAttachments: Collection<StagedAttachment> =
            stagedAttachments.values,
        remainingPendingWrites: Collection<PendingWrite> = outbox.values,
    ): PendingAssetCleanupResult = attachmentOwnershipMutex.withLock {
        cleanupPendingAssetsWithoutOwnersLocked(
            uris,
            remainingStagedAttachments,
            remainingPendingWrites,
        )
    }

    private suspend fun cleanupPendingAssetsWithoutOwnersLocked(
        uris: Collection<String>,
        remainingStagedAttachments: Collection<StagedAttachment> =
            stagedAttachments.values,
        remainingPendingWrites: Collection<PendingWrite> = outbox.values,
    ): PendingAssetCleanupResult {
        val releasableUris = pendingAttachmentUrisWithoutOwners(
            candidates = uris,
            remainingStagedAttachments = remainingStagedAttachments,
            remainingPendingWrites = remainingPendingWrites,
        )
        return PendingAssetCleanupResult(
            releasableUris = releasableUris,
            succeeded = releasableUris.isEmpty() || releasePendingAssets(releasableUris),
        )
    }

    /** Physical cleanup; every caller must first exclude all remaining owners. */
    private suspend fun releasePendingAssets(uris: Collection<String>): Boolean {
        val application = getApplication<Application>()
        val resolver = application.contentResolver
        val authority = "${application.packageName}.files"
        val directory = File(application.filesDir, "Basstok/PendingAssets")
        return try {
            withContext(Dispatchers.IO) {
                val canonicalDirectory = runCatching { directory.canonicalFile }
                    .getOrNull() ?: return@withContext false
                uris.asSequence().map(Uri::parse).all { uri ->
                    if (uri.authority == authority) {
                        val file = uri.lastPathSegment
                            ?.let { File(directory, it) }
                            ?.let { runCatching { it.canonicalFile }.getOrNull() }
                        file != null && file.parentFile == canonicalDirectory &&
                            (!file.exists() || file.delete() && !file.exists())
                    } else if (uri.scheme == "content") {
                        val retained = resolver.persistedUriPermissions.any {
                            it.uri == uri && it.isReadPermission
                        }
                        if (retained) {
                            resolver.releasePersistableUriPermission(
                                uri, Intent.FLAG_GRANT_READ_URI_PERMISSION,
                            )
                        }
                        resolver.persistedUriPermissions.none {
                            it.uri == uri && it.isReadPermission
                        }
                    } else {
                        false
                    }
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
    }

    private suspend fun releaseUnownedPersistedReadGrants(
        durableOwnerUris: Collection<String>,
    ): Boolean {
        val resolver = getApplication<Application>().contentResolver
        return try {
            withContext(Dispatchers.IO) {
                val heldReadGrantUris = resolver.persistedUriPermissions
                    .filter { it.isReadPermission }
                    .map { it.uri.toString() }
                val releases = unownedPersistedReadGrantUris(
                    heldReadGrantUris = heldReadGrantUris,
                    durableOwnerUris = durableOwnerUris,
                ) ?: return@withContext false
                releases.all { encoded ->
                    val uri = Uri.parse(encoded)
                    resolver.releasePersistableUriPermission(
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION,
                    )
                    resolver.persistedUriPermissions.none {
                        it.uri == uri && it.isReadPermission
                    }
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
    }

    private suspend fun cleanupUnownedPendingAssetsOrQuarantine(
        uris: Collection<String>,
    ) {
        try {
            attachmentOwnershipMutex.withLock {
                cleanupUnownedPendingAssetsOrQuarantineLocked(uris)
            }
        } catch (_: UnsafePendingAssetCleanupException) {
            invalidateSessionForUnsafeRetryPersistence()
        }
    }

    private suspend fun cleanupUnownedPendingAssetsOrQuarantineLocked(
        uris: Collection<String>,
    ) {
        val result = cleanupPendingAssetsWithoutOwnersLocked(uris)
        if (!result.succeeded) {
            if (result.releasableUris.isNotEmpty() &&
                result.releasableUris.all(::isPendingAssetQuarantineUri)) {
                // App-owned captures are quarantined from creation. A failed
                // delete leaves them cleanup-only for the bounded startup
                // sweep; no durable mutation can adopt them implicitly.
                return
            }
            // There is no durable staging/outbox owner left from which a
            // later process can prove cleanup. Refuse the credential rather
            // than permit that ambiguous local state to cross a relaunch.
            throw UnsafePendingAssetCleanupException()
        }
    }

    private fun isPendingAssetQuarantineUri(encoded: String): Boolean {
        val application = getApplication<Application>()
        val uri = Uri.parse(encoded)
        if (uri.authority != "${application.packageName}.files") return false
        val name = uri.lastPathSegment ?: return false
        val directory = runCatching {
            pendingAssetDirectory(application.filesDir).canonicalFile
        }.getOrNull() ?: return false
        val file = runCatching { File(directory, name).canonicalFile }
            .getOrNull() ?: return false
        return file.parentFile == directory
    }

    private fun launchDetail(
        generation: Long,
        onPresentationClosed: (suspend () -> Unit)? = null,
        block: suspend () -> Unit,
    ): Job {
        val admittedSessionGeneration = sessionAuthorizationGeneration
        return viewModelScope.launch {
        if (!detailLoadFence.accepts(generation)) return@launch
        _state.value = _state.value.copy(refreshing = true, error = null)
        try {
            block()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (admittedSessionGeneration == sessionAuthorizationGeneration &&
                failure is ApiFailure && failure.code == "member_admission_required") {
                connect(_state.value.serverUrl)
            } else if (admittedSessionGeneration == sessionAuthorizationGeneration &&
                failure is ApiFailure && failure.isDefinitivePresentationClosure &&
                onPresentationClosed != null) {
                onPresentationClosed()
            } else if (detailLoadFence.accepts(generation)) {
                val retained = _state.value.contents.isNotEmpty() ||
                    _state.value.chats.isNotEmpty()
                _state.value = _state.value.copy(
                    error = userMessage(failure),
                    offline = retained,
                )
            }
        } finally {
            if (detailLoadFence.accepts(generation)) {
                detailLoadTarget = null
                detailLoad = null
                _state.value = _state.value.copy(refreshing = false)
            }
        }
        }
    }

    private fun launch(
        refresh: Boolean = false,
        stillCurrent: () -> Boolean = { true },
        block: suspend () -> Unit,
    ) = viewModelScope.launch {
        if (!stillCurrent()) return@launch
        val admittedSessionGeneration = sessionAuthorizationGeneration
        _state.value = _state.value.copy(busy = !refresh, refreshing = refresh, error = null)
        try { block() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (stillCurrent()) {
                if (admittedSessionGeneration == sessionAuthorizationGeneration &&
                    failure is ApiFailure && failure.code == "member_admission_required") {
                    connect(_state.value.serverUrl)
                    return@launch
                }
                val retained = _state.value.contents.isNotEmpty() ||
                    _state.value.chats.isNotEmpty()
                _state.value = _state.value.copy(
                    error = userMessage(failure),
                    offline = retained,
                )
            }
        } finally {
            if (stillCurrent()) {
                _state.value = _state.value.copy(busy = false, refreshing = false)
            }
        }
    }

    override fun onCleared() {
        closeSecureChat()
        phoneRuntime.setForeground(false)
        super.onCleared()
    }

    private fun userMessage(failure: Exception): String = when (failure) {
        is ApiFailure -> failure.message ?: localized("Basstok couldn’t complete that request.")
        is IllegalArgumentException, is IllegalStateException ->
            failure.message ?: localized("Basstok couldn’t complete that request.")
        else -> localized("Couldn’t reach this community. Check your connection and try again.")
    }
}

private fun JSONObject.optionalLong(name: String): Long? =
    if (has(name) && !isNull(name)) getLong(name) else null

private fun <T> JSONObject.items(
    name: String,
    decode: (JSONObject) -> T,
): List<T> {
    val values = optJSONArray(name) ?: return emptyList()
    return buildList(values.length()) {
        repeat(values.length()) { add(decode(values.getJSONObject(it))) }
    }
}

private fun JSONObject.strings(name: String): List<String> {
    val values = optJSONArray(name) ?: return emptyList()
    return buildList(values.length()) {
        repeat(values.length()) { add(values.getString(it)) }
    }
}
