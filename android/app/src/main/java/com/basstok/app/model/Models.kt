package com.basstok.app.model

import com.basstok.app.localized

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject


enum class CallingRegistration { not_connected, unavailable, connecting, reconnecting, registered }
data class CallingConnection(val connectionId: String, val address: String, val faxReceivingEnabled: Boolean)
data class ChatCalling(val connection: CallingConnection?, val canManage: Boolean, val registration: CallingRegistration,
    val sipMessageAvailable: Boolean, val faxReceivingSupported: Boolean, val faxSendingAvailable: Boolean)
class ChatCallingInput(val registrar: String, val username: String, val password: String,
    val port: Int = 5061, val realm: String = "")
sealed interface ChatCallingAction {
    data object Load : ChatCallingAction
    class Connect(val input: ChatCallingInput) : ChatCallingAction
    data object Remove : ChatCallingAction
    data object Reconnect : ChatCallingAction
    class FaxReceiving(val connectionId: String, val enabled: Boolean) : ChatCallingAction
}
enum class PhoneCallStatus { ringing, connecting, live, ended }
enum class PhoneCallDirection { incoming, outgoing }
enum class PhoneCallEndReason { none, cancelled, timeout, disconnected, unavailable, hangup, insufficient_credit, destination_unavailable }
enum class PhoneEndpointRole { caller, callee }
data class PhoneCall(
    val id: String, val chatId: String?, val remoteAddress: String,
    val status: PhoneCallStatus, val endedReason: PhoneCallEndReason,
    val memberId: String?, val createdAt: String, val expiresAt: String,
    val direction: PhoneCallDirection,
)
class PhoneCallAnswer(
    val call: PhoneCall, val registrarUri: String, val answerToken: String,
    val tlsCertificatePem: String, val endpointRole: PhoneEndpointRole,
) {
    init {
        require(tlsCertificatePem.toByteArray(Charsets.UTF_8).size in 1..16384)
        require('\u0000' !in tlsCertificatePem)
    }

    fun setupTimeoutMillis(now: Long = System.currentTimeMillis()): Long {
        val remaining = java.time.Instant.parse(call.expiresAt).toEpochMilli() - now
        require(remaining > 0)
        return minOf(remaining, if (endpointRole == PhoneEndpointRole.caller) 45_000 else 90_000)
    }
}

internal fun chatCalling(value: JSONObject) = ChatCalling(
    if (!value.has("connection") || value.isNull("connection")) null else value.getJSONObject("connection").let {
        CallingConnection(it.strictString("connection_id"), it.strictString("address"), it.requiredBoolean("fax_receiving_enabled"))
    },
    value.requiredBoolean("can_manage"), CallingRegistration.valueOf(value.strictString("registration")),
    value.requiredBoolean("sip_message_available"),
    value.requiredBoolean("fax_receiving_supported"),
    value.requiredBoolean("fax_sending_available"),
)
internal fun phoneCall(value: JSONObject) = PhoneCall(
    value.strictString("id"), value.optionalStrictString("chat_id"), value.strictString("remote_address"),
    PhoneCallStatus.valueOf(value.strictString("status")), PhoneCallEndReason.valueOf(value.strictString("ended_reason")),
    value.optionalStrictString("member_id"), value.strictString("created_at"), value.strictString("expires_at"),
    PhoneCallDirection.valueOf(value.strictString("direction")),
)
internal fun validCallingNumber(value: String) = value.matches(Regex("\\+[1-9][0-9]{1,14}"))
internal fun phoneCallAnswer(value: JSONObject) = PhoneCallAnswer(
    phoneCall(value.getJSONObject("call")), value.strictString("registrar_uri"), value.strictString("answer_token"),
    value.strictString("tls_certificate_pem"), PhoneEndpointRole.valueOf(value.strictString("endpoint_role")),
)

data class Page<T>(val items: List<T>, val nextOffset: Long?)

data class AuthoredComment(val contentId: String, val contentTitle: String, val comment: Comment)

internal fun authoredComment(value: JSONObject) = AuthoredComment(
    value.getString("content_id"), value.getString("content_title"), comment(value.getJSONObject("comment")),
)

// Wire identity is not a translated display label.
enum class SafetySubjectKind { Content, Comment, Chat, Message, Member }
data class Account(
    val id: String,
    val name: String,
    val systemLabels: List<SystemLabel> = emptyList(),
    val notificationsPaused: Boolean = false,
) {
    init {
        validateSystemLabels(systemLabels, SystemLabelTarget.Account)
    }
}
// Foreground-only management data;
// credentials never enter saved community state or a generated toString().
data class CustomerStorageTarget(val endpoint: String, val region: String, val bucket: String)
enum class StorageCustody { Managed, Transferring, CustomerOwned }
data class StorageTransfer(val objectsCopied: Long, val bytesCopied: Long) {
    init { require(objectsCopied >= 0 && bytesCopied >= 0) }
}
data class AccountStorage(val custody: StorageCustody, val target: CustomerStorageTarget?, val transfer: StorageTransfer? = null) {
    init {
        require((custody != StorageCustody.Managed) == (target != null))
        require((custody == StorageCustody.Transferring) == (transfer != null))
    }
}
class CustomerStorageInput(
    val target: CustomerStorageTarget,
    private val accessKeyId: String,
    private val secretAccessKey: String,
    private val sessionToken: String? = null,
) {
    internal fun requestBody(): JSONObject = JSONObject()
        .put("target", JSONObject().put("endpoint", target.endpoint).put("region", target.region).put("bucket", target.bucket))
        .put("credentials", JSONObject().put("access_key_id", accessKeyId).put("secret_access_key", secretAccessKey)
            .apply { if (sessionToken != null) put("session_token", sessionToken) })
}
internal fun accountStorage(value: JSONObject): AccountStorage {
    val custody = when (value.getString("custody")) {
        "managed" -> StorageCustody.Managed
        "transferring" -> StorageCustody.Transferring
        "customer_owned" -> StorageCustody.CustomerOwned
        else -> throw JSONException(localized("Unknown storage custody."))
    }
    val target = if (value.has("target")) value.getJSONObject("target").let {
        CustomerStorageTarget(it.getString("endpoint"), it.getString("region"), it.getString("bucket"))
    } else null
    val transfer = if (value.has("transfer")) value.getJSONObject("transfer").let {
        StorageTransfer(it.requiredLong("objects_copied"), it.requiredLong("bytes_copied"))
    } else null
    return AccountStorage(custody, target, transfer)
}

enum class SmtpSecurity(val wire: String) { Tls("implicit_tls"), StartTls("starttls") }
data class SmtpEndpoint(val sender: String, val host: String, val port: Int, val security: SmtpSecurity) {
    init { require(port in 1..65535 && sender.length <= 254 && host.length <= 253) }
}
data class CommunityEmail(val smtp: SmtpEndpoint?)
class CommunityEmailInput(val endpoint: SmtpEndpoint, private val username: String, private val password: String) {
    internal fun requestBody() = JSONObject()
        .put("endpoint", JSONObject().put("sender", endpoint.sender).put("host", endpoint.host)
            .put("port", endpoint.port).put("security", endpoint.security.wire))
        .put("credentials", JSONObject().put("username", username).put("password", password))
}
internal fun communityEmail(value: JSONObject): CommunityEmail = CommunityEmail(
    (if (value.has("smtp")) value.getJSONObject("smtp") else null)?.let { smtp ->
        SmtpEndpoint(smtp.getString("sender"), smtp.getString("host"), smtp.getInt("port"),
            SmtpSecurity.entries.firstOrNull { it.wire == smtp.getString("security") }
                ?: throw JSONException("Invalid connection security."))
    },
)


// Public place covered by a Topic,
// not any Member's or device's location.
data class TopicLocation(val latitude: Double, val longitude: Double) {
    init { require(latitude.isFinite() && latitude in -90.0..90.0 && longitude.isFinite() && longitude in -180.0..180.0) }
}
data class Label(val id: String, val name: String, val location: TopicLocation? = null)
data class Reference(val id: String)
data class Author(val memberId: String?, val displayName: String?) {
    init {
        require(memberId == null || !displayName.isNullOrBlank()) {
            localized("Linked Authorship requires an event-time display name.")
        }
    }

    val label: String get() = displayName?.trim()?.takeIf(String::isNotEmpty) ?: localized("Member")
}
enum class MemberConnectionStatus(val wire: String) {
    Pending("pending"),
    Accepted("accepted");

    companion object {
        fun fromWire(value: String) = entries.first { it.wire == value }
    }
}

data class MemberConnection(
    val requesterMemberId: String,
    val recipientMemberId: String,
    val status: MemberConnectionStatus,
    val requestedAt: String,
    val acceptedAt: String?,
    val requesterAccountId: String? = null,
    val recipientAccountId: String? = null,
) {
    init {
        require(requesterMemberId.isNotBlank() && recipientMemberId.isNotBlank() &&
            requesterMemberId != recipientMemberId) {
            "A Member Connection requires two distinct Members."
        }
        require(requestedAt.isNotBlank()) {
            "A Member Connection requires its request time."
        }
        require((status == MemberConnectionStatus.Accepted) == (acceptedAt != null)) {
            "A Member Connection's acceptance state is contradictory."
        }
        require(acceptedAt == null || acceptedAt.isNotBlank()) {
            "A Member Connection's acceptance time is invalid."
        }
    }

    fun involves(first: MemberIdentity, second: MemberIdentity): Boolean {
        val left = requesterAccountId?.let { MemberIdentity(it, requesterMemberId) } ?: return false
        val right = recipientAccountId?.let { MemberIdentity(it, recipientMemberId) } ?: return false
        return left == first && right == second || left == second && right == first
    }

    fun involves(firstMemberId: String, secondMemberId: String): Boolean =
        requesterMemberId == firstMemberId && recipientMemberId == secondMemberId ||
            requesterMemberId == secondMemberId && recipientMemberId == firstMemberId

    fun isIncomingFor(memberId: String): Boolean =
        status == MemberConnectionStatus.Pending && recipientMemberId == memberId
}

fun List<MemberConnection>.between(
    firstMemberId: String,
    secondMemberId: String,
): MemberConnection? = singleOrNull { it.involves(firstMemberId, secondMemberId) }

data class MemberSafety(
    val requiredTermsVersion: String,
    val acceptedTermsVersion: String?,
    val blockedMembers: List<MemberIdentity>,
    val deletionRequestedAt: String?,
    val recoveryEmail: String? = null,
    val recoveryEmailVerifiedAt: String? = null,
    val pendingInitialFounder: Boolean = false,
    val hasPasskey: Boolean = false,
    val canReadAdministration: Boolean = false,
    val canUseManagedPhone: Boolean = false,
) {
    val saved: Boolean get() = hasPasskey || recoveryEmailVerifiedAt != null
    val termsAccepted: Boolean get() = acceptedTermsVersion == requiredTermsVersion
}
enum class SystemLabel(val wire: String) {
    Supporter("supporter"),
    Team("team"),
    Moderator("moderator"),
    Manager("manager"),
    MembersOnly("members_only"),
    SupportersOnly("supporters_only"),
    TeamOnly("team_only"),
    NeedsReview("needs_review"),
    Hidden("hidden"),
    RepliesPaused("replies_paused"),
    Featured("featured");

    companion object {
        fun fromWire(value: String): SystemLabel =
            entries.firstOrNull { it.wire == value }
                ?: throw IllegalArgumentException(localized("Unknown System Label: {0}", value))
    }
}

private enum class SystemLabelTarget {
    Account,
    Content,
    Comment,
    Member,
}

private val memberAuthoritySystemLabels = setOf(
    SystemLabel.Team,
    SystemLabel.Moderator,
    SystemLabel.Manager,
)
private val memberSystemLabels = memberAuthoritySystemLabels + SystemLabel.Supporter
private val audienceSystemLabels = setOf(
    SystemLabel.MembersOnly,
    SystemLabel.SupportersOnly,
    SystemLabel.TeamOnly,
)
private val moderationSystemLabels = setOf(
    SystemLabel.NeedsReview,
    SystemLabel.Hidden,
)
private val contentSystemLabels = audienceSystemLabels + moderationSystemLabels + setOf(
    SystemLabel.RepliesPaused,
    SystemLabel.Featured,
)

private fun validateSystemLabels(labels: List<SystemLabel>, target: SystemLabelTarget) {
    require(labels.toSet().size == labels.size) {
        localized("{0} has duplicate System Labels.", target)
    }
    val allowed = when (target) {
        SystemLabelTarget.Account -> audienceSystemLabels
        SystemLabelTarget.Content -> contentSystemLabels
        SystemLabelTarget.Comment -> moderationSystemLabels
        SystemLabelTarget.Member -> memberSystemLabels
    }
    require(labels.all(allowed::contains)) {
        localized("{0} has an inapplicable System Label.", target)
    }
    require(labels.count(memberAuthoritySystemLabels::contains) <= 1) {
        localized("{0} has conflicting Member authority System Labels.", target)
    }
    require(labels.count(audienceSystemLabels::contains) <= 1) {
        localized("{0} has conflicting audience System Labels.", target)
    }
    require(labels.count(moderationSystemLabels::contains) <= 1) {
        localized("{0} has conflicting moderation System Labels.", target)
    }
}

data class Member(
    val id: String,
    val handle: String,
    val displayName: String,
    val systemLabels: List<SystemLabel>,
    val createdAt: String?,
    val avatar: Reference?,
    val description: String? = null,
    val attribution: String? = null,
) {
    init {
        validateSystemLabels(systemLabels, SystemLabelTarget.Member)
    }
}

data class ManagedApp(
    val id: String,
    val name: String,
    val description: String,
    val enabled: Boolean,
    val scope: String,
    val permissions: List<String>,
    val contentLabelId: String,
    val contentLabelName: String?,
    val welcomeMessage: String?,
)

data class ManagedAppCatalog(val available: Boolean, val items: List<ManagedApp>)

internal fun managedAppCatalog(value: JSONObject): ManagedAppCatalog {
    val items = value.getJSONArray("items")
    require(items.length() <= 32) { localized("Basstok returned too many Apps.") }
    val apps = List(items.length()) { index ->
        val item = items.getJSONObject(index)
        val permissions = item.getJSONArray("permissions")
        require(permissions.length() <= 16) { localized("Basstok returned too many permissions.") }
        ManagedApp(
            id = item.getString("id"), name = item.getString("name"),
            description = item.getString("description"),
            enabled = item.requiredBoolean("enabled"), scope = item.getString("scope"),
            permissions = List(permissions.length()) { permissions.getString(it) },
            contentLabelId = item.getString("content_label_id"),
            contentLabelName = item.optionalString("content_label_name"),
            welcomeMessage = item.optionalString("welcome_message"),
        )
    }
    require(apps.map { it.id }.distinct().size == apps.size) {
        localized("Basstok returned duplicate Apps.")
    }
    return ManagedAppCatalog(value.requiredBoolean("available"), apps)
}

enum class NewsLinkKind { pdf, video, audio }
data class NewsMediaLink(val url: String, val label: String, val kind: NewsLinkKind)

internal fun newsMediaLinks(value: JSONObject): List<NewsMediaLink> {
    val links = value.optJSONArray("media_links") ?: return emptyList()
    // Advisory metadata must never prevent reading the canonical body.
    return (0 until minOf(links.length(), 64)).mapNotNull { index ->
        val link = links.optJSONObject(index) ?: return@mapNotNull null
        val url = link.opt("url") as? String ?: return@mapNotNull null
        val label = link.opt("label") as? String ?: return@mapNotNull null
        val kind = NewsLinkKind.entries.firstOrNull { it.name == link.opt("kind") } ?: return@mapNotNull null
        NewsMediaLink(url, label, kind).takeIf { url.length in 1..8192 && label.length <= 4096 }
    }
}

data class Content(
    val id: String,
    val title: String,
    val body: String,
    val labels: List<Reference>,
    val systemLabels: List<SystemLabel>,
    val author: Author,
    val createdAt: String?,
    val updatedAt: String?,
    val views: Long,
    val assetIds: List<String>,
    val attribution: String? = null,
    val mediaLinks: List<NewsMediaLink> = emptyList(),
) {
    init {
        validateSystemLabels(systemLabels, SystemLabelTarget.Content)
    }

    val authorLabel: String get() = author.label
}

data class ContentCapabilities(
    val canComment: Boolean,
    val canEngage: Boolean,
    val canModerate: Boolean,
)

data class ContentSummary(
    val id: String,
    val title: String,
    val excerpt: String,
    val labels: List<Reference>,
    val systemLabels: List<SystemLabel>,
    val author: Author,
    val createdAt: String?,
    val updatedAt: String?,
    val views: Long,
    val commentCount: Long,
    val attribution: String? = null,
) {
    init {
        validateSystemLabels(systemLabels, SystemLabelTarget.Content)
    }

    val authorLabel: String get() = author.label
}

internal fun Content.summary(): ContentSummary {
    val bytes = body.toByteArray(Charsets.UTF_8)
    var length = minOf(bytes.size, 240)
    while (length > 0 && length < bytes.size &&
        (bytes[length].toInt() and 0xc0) == 0x80) {
        length--
    }
    val excerpt = String(bytes, 0, length, Charsets.UTF_8) +
        if (length < bytes.size) "…" else ""
    return ContentSummary(
        id = id,
        title = title,
        excerpt = excerpt,
        labels = labels,
        systemLabels = systemLabels,
        author = author,
        createdAt = createdAt,
        updatedAt = updatedAt,
        views = views,
        commentCount = 0,
        attribution = attribution,
    )
}

data class Comment(
    val id: String,
    val body: String,
    val systemLabels: List<SystemLabel>,
    val parentId: String?,
    val author: Author,
    val createdAt: String?,
    val updatedAt: String?,
    val assetIds: List<String>,
    val attribution: String? = null,
    val pending: Boolean = false,
    val failed: Boolean = false,
) {
    init {
        validateSystemLabels(systemLabels, SystemLabelTarget.Comment)
    }

    val authorLabel: String get() = author.label
}

data class PhotoCredit(
    val creators: List<String>,
    val sourceUrl: String,
    val license: String,
    val licenseUrl: String? = null,
    val modifications: String? = null,
    val notice: String? = null,
    val context: String? = null,
)

data class Asset(
    val id: String,
    val name: String,
    val mediaType: String,
    val size: Long,
    val sha256: String,
    val photoCredit: PhotoCredit? = null,
)

enum class CallMedia(val wire: String) {
    Audio("audio"),
    Video("video");

    companion object {
        fun fromWire(value: String) = entries.first { it.wire == value }
    }
}

enum class CallStatus(val wire: String) {
    Ringing("ringing"),
    Live("live"),
    Ended("ended"),
    Interrupted("interrupted");

    companion object {
        fun fromWire(value: String) = entries.first { it.wire == value }
    }
}

enum class CallRecordingStatus(val wire: String) {
    Off("off"),
    AwaitingConsent("awaiting_consent"),
    Recording("recording"),
    Declined("declined");

    companion object {
        fun fromWire(value: String) = entries.first { it.wire == value }
    }
}

enum class CallSignalKind(val wire: String) {
    Offer("offer"),
    Answer("answer"),
    IceCandidate("ice_candidate");

    companion object {
        fun fromWire(value: String) = entries.first { it.wire == value }
    }
}

data class CallParticipant(
    val memberId: String,
    val displayName: String,
    val joined: Boolean,
    val outboundKbps: Int,
    val accountId: String,
    // The last generation is retained for rejoin and exact departure.
    val endpointId: String?,
)

data class CallSignal(
    val id: String,
    val sequence: Long,
    val fromMemberId: String,
    val toMemberId: String,
    val kind: CallSignalKind,
    val sessionDescription: String?,
    val candidate: String?,
    val sdpMid: String?,
    val sdpMLineIndex: Int?,
    val fromEndpointId: String,
    val toEndpointId: String,
)

data class BasstokCall(
    val id: String,
    val ownerAccountId: String,
    val startedByMemberId: String,
    val startedByAccountId: String,
    val media: CallMedia,
    val status: CallStatus,
    val endpointState: CallEndpointState,
    val recordingStatus: CallRecordingStatus,
    val recordingRequestedByMemberId: String?,
    val recordingConsentedMemberIds: List<String>,
    val participants: List<CallParticipant>,
    val signals: List<CallSignal>,
    val createdAt: String,
    val expiresAt: String,
)

enum class CallRecordingUploadMethod { Dynamic, Presigned }

data class CallRecordingUpload(
    val assetId: String,
    val method: CallRecordingUploadMethod,
    val initiationUrl: String?,
    val partUrls: List<String>?,
    val completionUrl: String?,
    val abortUrl: String?,
    val expiresAt: String,
    val partSize: Int,
)

data class Participant(val id: String, val displayName: String, val handle: String? = null, val accountId: String? = null) {
    val identity: MemberIdentity? get() = accountId?.let { MemberIdentity(it, id) }
    val identityLabel: String?
        get() = displayName.trim().takeIf(String::isNotEmpty)
            ?: handle?.takeIf(String::isNotEmpty)?.let { "@$it" }
}
data class MessageEmail(
    val claimedFrom: String,
    val subject: String,
)

// An authorized static received point, not a location fix.
data class MessageLocation(val latitude: Double, val longitude: Double) {
    init { require(latitude.isFinite() && latitude in -90.0..90.0 && longitude.isFinite() && longitude in -180.0..180.0) }
    internal fun mapUri(): String = "geo:$latitude,$longitude?q=$latitude,$longitude"
}

data class Message(
    val id: String,
    val memberId: String?,
    val body: String,
    val createdAt: String?,
    val updatedAt: String?,
    val assetIds: List<String>,
    val attribution: String? = null,
    val pending: Boolean = false,
    val failed: Boolean = false,
    val email: MessageEmail? = null,
    val sms: MessageSms? = null,
    val sip: MessageSip? = null,
    val fax: MessageFax? = null,
    val outgoingEmail: MessageOutgoingEmail? = null,
    val authorAccountId: String? = null,
    val historicalAuthor: String? = null,
    val authorshipType: String? = null,
    val location: MessageLocation? = null,
) {
    init {
        if (authorshipType == null) {
            require((memberId != null) != (email != null || sms?.direction == "incoming" || sip?.direction == "incoming" || fax?.direction == "incoming"))
        }
        require(authorAccountId == null || memberId != null)
        require(listOfNotNull(email, outgoingEmail, sms, sip, fax).size <= 1)
        require(location == null || listOfNotNull(email, outgoingEmail, sms, sip, fax).isEmpty())
        require(memberId == null || memberId.isNotBlank())
        require(fax == null || body.isEmpty() && assetIds.size == 1 && createdAt != null && updatedAt == null && attribution == null)
        require(outgoingEmail == null || assetIds.isEmpty() && createdAt != null && updatedAt == null && attribution == null)
    }
}

data class Chat(
    val id: String,
    val title: String?,
    val participantIds: List<String>,
    val createdByMemberId: String?,
    val createdAt: String?,
    val assetIds: List<String>,
    val participants: List<Participant>,
    val latestMessage: Message?,
    val attribution: String? = null,
    val incomingEmailAddress: String? = null,
    val phoneNumber: String? = null,
    val callingAddress: String? = null,
    val importedHistory: Boolean = false,
    val ownerAccountId: String? = null,
    val participantIdentities: List<MemberIdentity> = emptyList(),
    val createdBy: MemberIdentity? = null,
) {
    fun hasForeignMembers(): Boolean = participantIdentities.any { it.accountId != ownerAccountId }

    fun displayTitleFor(owner: MemberIdentity?): String {
        if (participantIdentities.isEmpty() || owner == null) return displayTitle(owner?.memberId)
        val twoPerson = participantIdentities.size == 2 && owner in participantIdentities
        title?.takeIf { it.isNotBlank() && !twoPerson }?.let { return it }
        if (participantIdentities.singleOrNull() == owner) {
            return participants.firstOrNull { it.identity == owner }?.identityLabel ?: localized("Myself")
        }
        return participants.filter { it.identity != owner }.mapNotNull { it.identityLabel }
            .joinToString(", ").ifBlank { localized("Messages") }
    }


    fun displayTitle(currentMemberId: String?): String {
        val twoPerson = participantIds.size == 2 && currentMemberId in participantIds
        title?.takeIf { it.isNotBlank() && !twoPerson }?.let { return it }
        if (participantIds.size == 1 && participantIds.single() == currentMemberId) {
            return participants.firstOrNull { it.id == currentMemberId }?.identityLabel ?: localized("Myself")
        }
        return participants.filter { it.id != currentMemberId }.mapNotNull { it.identityLabel }
            .joinToString(", ").ifBlank { localized("Messages") }
    }

    fun directOtherMemberId(currentMemberId: String?): String? {
        currentMemberId ?: return null
        if (title != null) return null
        if (participantIds.distinct().size != 2 || currentMemberId !in participantIds) return null
        return participantIds.singleOrNull { it != currentMemberId }
    }

    fun canStartCall(
        currentMemberId: String?,
        connections: List<MemberConnection>,
    ): Boolean {
        currentMemberId ?: return false
        if (importedHistory || hasForeignMembers()) return false
        val others = participantIds.distinct().filter { it != currentMemberId }
        return currentMemberId in participantIds && others.isNotEmpty() && others.all { other ->
            connections.between(currentMemberId, other)?.status ==
                MemberConnectionStatus.Accepted
        }
    }
}

data class Notification(
    val id: String,
    val kind: String,
    val actorMemberId: String?,
    val read: Boolean,
    val contentId: String?,
    val commentId: String?,
    val chatId: String?,
    val messageId: String?,
    val createdAt: String?,
    val actor: Participant?,
    val targetLabel: String,
    val preview: String,
)

data class SearchHit(
    val contentId: String,
    val title: String,
    val excerpt: String,
    val labels: List<Label>,
    val systemLabels: List<SystemLabel>,
    val createdAt: String?,
) {
    init {
        validateSystemLabels(systemLabels, SystemLabelTarget.Content)
    }
}

internal fun JSONObject.optionalString(name: String): String? =
    if (has(name) && !isNull(name)) getString(name) else null

internal fun JSONObject.optionalObject(name: String): JSONObject? =
    if (!has(name) || isNull(name)) null else getJSONObject(name)

internal fun JSONObject.optionalArray(name: String): JSONArray? =
    if (!has(name) || isNull(name)) null else getJSONArray(name)

internal fun JSONObject.requiredBoolean(name: String): Boolean =
    (get(name) as? Boolean)
        ?: throw JSONException(localized("Required response field is not a boolean: {0}", name))

internal fun JSONObject.requiredLong(
    name: String,
    minimum: Long = Long.MIN_VALUE,
    maximum: Long = Long.MAX_VALUE,
): Long {
    val value = get(name)
    if (value !is Number) throw JSONException(localized("Required response field is not an integer: {0}", name))
    val decoded = value.toString().toLongOrNull()
        ?: throw JSONException(localized("Required response field is not an integer: {0}", name))
    if (decoded !in minimum..maximum) {
        throw JSONException(localized("Required response field is outside its valid range: {0}", name))
    }
    return decoded
}

internal fun JSONObject.requiredInt(
    name: String,
    minimum: Int = Int.MIN_VALUE,
    maximum: Int = Int.MAX_VALUE,
): Int = requiredLong(name, minimum.toLong(), maximum.toLong()).toInt()

private fun JSONObject.optionalInt(name: String, minimum: Int = Int.MIN_VALUE): Int? =
    if (!has(name) || isNull(name)) null else requiredInt(name, minimum)

private fun JSONObject.optionalLong(name: String, minimum: Long = Long.MIN_VALUE): Long? =
    if (!has(name) || isNull(name)) null else requiredLong(name, minimum)

internal fun JSONArray.requiredInt(
    index: Int,
    minimum: Int = Int.MIN_VALUE,
    maximum: Int = Int.MAX_VALUE,
): Int {
    val value = get(index)
    if (value !is Number) throw JSONException(localized("Response array item is not an integer: {0}", index))
    val decoded = value.toString().toIntOrNull()
        ?: throw JSONException(localized("Response array item is not an integer: {0}", index))
    if (decoded !in minimum..maximum) {
        throw JSONException(localized("Response array item is outside its valid range: {0}", index))
    }
    return decoded
}

private fun JSONArray.references(): List<Reference> = buildList(length()) {
    repeat(length()) { add(Reference(getJSONObject(it).getString("id"))) }
}
private fun JSONArray.ids(): List<String> = references().map(Reference::id)
private fun JSONArray.systemLabels(): List<SystemLabel> = buildList(length()) {
    repeat(length()) { add(SystemLabel.fromWire(getString(it))) }
}
private fun JSONObject.author() = getJSONObject("authorship").let { value ->
    val memberId = value.optionalString("member_id")
    val displayName = value.optionalString("display_name")
    Author(memberId, displayName)
}
internal fun account(value: JSONObject) = Account(
    id = value.getString("id"),
    name = value.getString("name"),
    notificationsPaused = value.getBoolean("notifications_paused"),
    systemLabels = if (value.has("system_labels")) {
        value.getJSONArray("system_labels").systemLabels()
    } else {
        emptyList()
    },
)
internal fun label(value: JSONObject) = Label(value.getString("id"), value.getString("name"),
    value.optJSONObject("location")?.let { point ->
        val latitude = (point.opt("latitude") as? Number)?.toDouble()
        val longitude = (point.opt("longitude") as? Number)?.toDouble()
        if (latitude != null && longitude != null) runCatching { TopicLocation(latitude, longitude) }.getOrNull() else null
    })
internal fun member(value: JSONObject) = Member(
    id = value.getString("id"),
    handle = value.get("handle") as? String ?: throw JSONException("handle must be a string"),
    displayName = value.getString("display_name"),
    systemLabels = value.getJSONArray("system_labels").systemLabels(),
    createdAt = value.optionalString("created_at"),
    avatar = value.optJSONObject("avatar")?.let { Reference(it.getString("id")) },
    description = value.optionalString("description"),
    attribution = value.optionalString("attribution"),
)
internal fun memberConnection(value: JSONObject) = MemberConnection(
    requesterMemberId = value.getString("requester_member_id"),
    recipientMemberId = value.getString("recipient_member_id"),
    status = MemberConnectionStatus.fromWire(value.getString("status")),
    requestedAt = value.getString("requested_at"),
    acceptedAt = value.optionalString("accepted_at"),
)
internal fun wireMemberConnection(value: JSONObject): MemberConnection {
    val requester = memberIdentity(value.getJSONObject("requester"))
    val recipient = memberIdentity(value.getJSONObject("recipient"))
    require(requester.accountId == recipient.accountId)
    return MemberConnection(requester.memberId, recipient.memberId, MemberConnectionStatus.fromWire(value.strictString("status")),
        value.strictString("requested_at"), value.optionalStrictString("accepted_at"), requester.accountId, recipient.accountId)
}
internal fun accountSafety(value: JSONObject) = MemberSafety(
    requiredTermsVersion = value.getString("required_terms_version"),
    acceptedTermsVersion = value.optionalString("accepted_terms_version"),
    blockedMembers = value.getJSONArray("blocked_members").let { members ->
        List(members.length()) { memberIdentity(members.getJSONObject(it)) }
    },
    deletionRequestedAt = value.optionalString("deletion_requested_at"),
    recoveryEmail = value.optionalString("recovery_email"),
    recoveryEmailVerifiedAt = value.optionalString("recovery_email_verified_at"),
    pendingInitialFounder = value.requiredBoolean("pending_initial_founder"),
    canUseManagedPhone = value.has("can_use_managed_phone") && value.requiredBoolean("can_use_managed_phone"),
    hasPasskey = value.requiredBoolean("has_passkey"),
    canReadAdministration = value.requiredBoolean("can_read_administration"),
)
internal fun content(value: JSONObject) = Content(
    id = value.getString("id"), title = value.getString("title"), body = value.getString("body"),
    labels = value.getJSONArray("labels").references(),
    systemLabels = value.getJSONArray("system_labels").systemLabels(),
    author = value.author(), createdAt = value.optionalString("created_at"),
    updatedAt = value.optionalString("updated_at"),
    views = value.getJSONObject("engagement").requiredLong("views", minimum = 0),
    assetIds = value.getJSONArray("assets").ids(),
    attribution = value.optionalString("attribution"),
    mediaLinks = newsMediaLinks(value),
)
internal fun contentCapabilities(value: JSONObject) = ContentCapabilities(
    canComment = value.requiredBoolean("can_comment"),
    canEngage = value.requiredBoolean("can_engage"),
    canModerate = value.requiredBoolean("can_moderate"),
)
internal fun contentSummary(value: JSONObject) = ContentSummary(
    id = value.getString("id"), title = value.getString("title"),
    excerpt = value.getString("excerpt"),
    labels = value.getJSONArray("labels").references(),
    systemLabels = value.getJSONArray("system_labels").systemLabels(),
    author = value.author(), createdAt = value.optionalString("created_at"),
    updatedAt = value.optionalString("updated_at"),
    views = value.getJSONObject("engagement").requiredLong("views", minimum = 0),
    commentCount = value.requiredLong("comment_count", minimum = 0),
    attribution = value.optionalString("attribution"),
)
internal fun comment(value: JSONObject) = Comment(
    id = value.getString("id"), body = value.getString("body"),
    systemLabels = value.getJSONArray("system_labels").systemLabels(),
    parentId = value.optionalString("parent_id"), author = value.author(),
    createdAt = value.optionalString("created_at"), updatedAt = value.optionalString("updated_at"),
    assetIds = value.getJSONArray("assets").ids(),
    attribution = value.optionalString("attribution"),
)
internal fun photoCredit(value: JSONObject): PhotoCredit? =
    value.optionalObject("photo_credit")?.let { credit ->
        val creators = credit.getJSONArray("creators")
        PhotoCredit(
            creators = List(creators.length()) { index ->
                creators.get(index) as? String ?: throw JSONException("Expected photo creator")
            },
            sourceUrl = credit.strictString("source_url"),
            license = credit.strictString("license"),
            licenseUrl = credit.optionalStrictString("license_url"),
            modifications = credit.optionalStrictString("modifications"),
            notice = credit.optionalStrictString("notice"),
            context = credit.optionalStrictString("context"),
        )
    }

internal fun asset(value: JSONObject) = Asset(
    value.getString("id"), value.getString("name"), value.getString("media_type"),
    value.requiredLong("size", minimum = 0), value.getString("sha256"), photoCredit(value),
)
internal fun JSONObject.strictString(name: String): String =
    (get(name) as? String) ?: throw JSONException("Expected string: $name")

internal fun JSONObject.optionalStrictString(name: String): String? =
    if (!has(name) || isNull(name)) null else strictString(name)

internal fun wireMessage(value: JSONObject): Message {
    value.getJSONObject("authorship")
    return message(value)
}

internal fun message(value: JSONObject): Message {
    val authorship = value.optionalObject("authorship")
    val authorType = authorship?.strictString("type")
    val identity = when (authorType) {
        "member" -> memberIdentity(requireNotNull(authorship))
        "speaker", "system", "unclassified", "external", null -> null
        else -> throw JSONException("Unknown Message authorship")
    }
    if (authorType != null && value.has("member_id")) throw JSONException("Multiple Message authorship fields")
    if (authorType in setOf("speaker", "system", "unclassified")) requireNotNull(authorship).getJSONObject("source")
    return Message(
        value.strictString("id"),
        identity?.memberId ?: if (authorship == null) value.optionalStrictString("member_id") else null,
        value.strictString("body"), value.optionalString("created_at"), value.optionalString("updated_at"),
        value.getJSONArray("assets").ids(), value.optionalString("attribution"),
        email = value.optionalObject("email")?.let {
            MessageEmail(it.strictString("claimed_from"), it.strictString("subject"))
        },
        sms = value.optionalObject("sms")?.let(::messageSms),
        sip = value.optionalObject("sip")?.let(::messageSip),
        fax = value.optionalObject("fax")?.let(::messageFax),
        outgoingEmail = value.optionalObject("outgoing_email")?.let(::messageOutgoingEmail),
        authorAccountId = identity?.accountId,
        historicalAuthor = if (authorType == "speaker") requireNotNull(authorship).strictString("label") else null,
        authorshipType = authorType,
        location = if (!value.has("location") || value.isNull("location")) null else value.getJSONObject("location").let { point ->
            fun coordinate(name: String) = (point.get(name) as? Number)?.toDouble()
                ?: throw JSONException("Expected numeric Message location coordinate: $name")
            MessageLocation(coordinate("latitude"), coordinate("longitude"))
        },
    )
}
internal fun participant(value: JSONObject) = Participant(
    value.getString("id"), value.getString("display_name"), value.optionalStrictString("handle"),
)
internal fun chat(value: JSONObject) = qualifiedChat(value)
internal fun snapshotChat(value: JSONObject): Chat =
    if (value.has("owner_account_id")) qualifiedChat(value) else legacySnapshotChat(value)

private fun legacySnapshotChat(value: JSONObject) = Chat(
    id = value.getString("id"), title = value.optionalString("title"),
    participantIds = value.getJSONArray("participants").ids(),
    createdByMemberId = value.optionalString("created_by_member_id"),
    createdAt = value.optionalString("created_at"),
    assetIds = value.getJSONArray("assets").ids(),
    participants = value.getJSONArray("participant_members").let { array ->
        buildList(array.length()) { repeat(array.length()) { add(participant(array.getJSONObject(it))) } }
    },
    latestMessage = value.optionalObject("latest_message")?.let(::message),
    attribution = value.optionalString("attribution"),
    incomingEmailAddress = value.optionalStrictString("incoming_email_address"),
    phoneNumber = value.optionalStrictString("phone_number"),
    callingAddress = value.optionalStrictString("calling_address"),
    importedHistory = value.optBoolean("imported_history", false),
)
internal fun notification(value: JSONObject) = Notification(
    id = value.strictString("id"),
    kind = value.strictString("kind").also {
        require(it == "ContentComment" || it == "Message") {
            localized("Notification kind is not part of the API contract.")
        }
    },
    actorMemberId = value.optionalStrictString("actor_member_id"), read = value.requiredBoolean("read"),
    contentId = value.optionalStrictString("content_id"), commentId = value.optionalStrictString("comment_id"),
    chatId = value.optionalStrictString("chat_id"), messageId = value.optionalStrictString("message_id"),
    createdAt = value.optionalString("created_at"),
    actor = value.optionalObject("actor_member")?.let(::participant),
    targetLabel = value.optionalStrictString("target_label") ?: "", preview = value.optionalStrictString("preview") ?: "",
)
internal fun searchHit(value: JSONObject) = SearchHit(
    contentId = value.getString("content_id"), title = value.getString("title"),
    excerpt = value.getString("excerpt"), labels = value.getJSONArray("labels").let { array ->
        buildList(array.length()) { repeat(array.length()) { add(label(array.getJSONObject(it))) } }
    }, systemLabels = if (value.has("system_labels")) {
        value.getJSONArray("system_labels").systemLabels()
    } else {
        emptyList()
    },
    createdAt = value.optionalString("created_at"),
)
internal fun <T> page(value: JSONObject, decode: (JSONObject) -> T): Page<T> {
    val items = value.getJSONArray("items")
    return Page(
        buildList(items.length()) { repeat(items.length()) { add(decode(items.getJSONObject(it))) } },
        value.optionalLong("next_offset", minimum = 0),
    )
}

private fun Author.json() = JSONObject()
    .put("member_id", memberId)
    .put("display_name", displayName)

internal fun Content.json() = JSONObject()
    .put("id", id)
    .put("title", title)
    .put("body", body)
    .put("labels", JSONArray(labels.map { JSONObject().put("id", it.id) }))
    .put("system_labels", JSONArray(systemLabels.map(SystemLabel::wire)))
    .put("authorship", author.json())
    .put("created_at", createdAt)
    .put("updated_at", updatedAt)
    .put("engagement", JSONObject().put("views", views))
    .put("assets", JSONArray(assetIds.map { JSONObject().put("id", it) }))
    .put("attribution", attribution)

internal fun ContentSummary.summaryJson() = JSONObject()
    .put("id", id)
    .put("title", title)
    .put("excerpt", excerpt)
    .put("labels", JSONArray(labels.map { JSONObject().put("id", it.id) }))
    .put("system_labels", JSONArray(systemLabels.map(SystemLabel::wire)))
    .put("authorship", author.json())
    .put("created_at", createdAt)
    .put("updated_at", updatedAt)
    .put("engagement", JSONObject().put("views", views))
    .put("comment_count", commentCount)
    .put("attribution", attribution)

internal fun Comment.json() = JSONObject()
    .put("id", id)
    .put("body", body)
    .put("system_labels", JSONArray(systemLabels.map(SystemLabel::wire)))
    .put("parent_id", parentId)
    .put("authorship", author.json())
    .put("created_at", createdAt)
    .put("updated_at", updatedAt)
    .put("assets", JSONArray(assetIds.map { JSONObject().put("id", it) }))
    .put("attribution", attribution)

internal fun Message.json() = JSONObject()
    .put("fax", fax?.json())
    .put("sip", sip?.json())
    .put("sms", sms?.json())
    .put("location", location?.let { JSONObject().put("latitude", it.latitude).put("longitude", it.longitude) })
    .put("id", id)
    .apply {
        val canonicalType = authorshipType
        if (canonicalType == null) put("member_id", memberId)
        else {
            val author = JSONObject().put("type", canonicalType)
            if (canonicalType == "member") author.put("account_id", authorAccountId).put("member_id", memberId)
            if (canonicalType in setOf("speaker", "system", "unclassified")) {
                author.put("source", JSONObject()).put("label", historicalAuthor)
            }
            put("authorship", author)
        }
    }
    .put("body", body)
    .put("created_at", createdAt)
    .put("updated_at", updatedAt)
    .put("assets", JSONArray(assetIds.map { JSONObject().put("id", it) }))
    .put("attribution", attribution)
    .put("email", email?.let {
        JSONObject().put("claimed_from", it.claimedFrom)
            .put("subject", it.subject)
    })
    .put("outgoing_email", outgoingEmail?.let {
        JSONObject().put("connection_id", it.connectionId).put("from", it.from).put("to", it.to)
            .put("subject", it.subject).put("message_id", it.messageId).put("reply_to_message_id", it.replyToMessageId)
            .put("status", it.status.name).put("text", it.text)
    })

internal fun Asset.json() = JSONObject()
    .put("id", id)
    .put("name", name)
    .put("media_type", mediaType)
    .put("size", size)
    .put("sha256", sha256)
    .put("photo_credit", photoCredit?.let {
        JSONObject().put("creators", JSONArray(it.creators)).put("source_url", it.sourceUrl)
            .put("license", it.license).put("license_url", it.licenseUrl)
            .put("modifications", it.modifications).put("notice", it.notice).put("context", it.context)
    })

internal fun Chat.json(): JSONObject {
    val account = ownerAccountId ?: return legacySnapshot()
    val form = JSONObject().put("type", if (importedHistory) "imported_history" else "live")
        .put("phone_number", phoneNumber).put("calling_address", callingAddress)
    if (importedHistory) form.put("owner", createdBy?.json() ?: participantIdentities.first().json())
    return JSONObject().put("id", id).put("owner_account_id", account).put("form", form)
        .put("title", title).put("created_at", createdAt).put("attribution", attribution)
        .put("created_by", createdBy?.json())
        .put("participants", JSONArray(participantIdentities.map { JSONObject().put("member", it.json()) }))
        .put("participant_members", JSONArray(participants.map {
            JSONObject().put("member", requireNotNull(it.identity).json()).put("display_name", it.displayName).put("handle", it.handle)
        }))
        .put("latest_message", latestMessage?.json())
}

private fun Chat.legacySnapshot() = JSONObject().put("imported_history", importedHistory)
    .put("phone_number", phoneNumber)
    .put("calling_address", callingAddress)
    .put("id", id)
    .put("title", title)
    .put("incoming_email_address", incomingEmailAddress)
    .put("participants", JSONArray(participantIds.map { JSONObject().put("id", it) }))
    .put("created_by_member_id", createdByMemberId)
    .put("created_at", createdAt)
    .put("assets", JSONArray(assetIds.map { JSONObject().put("id", it) }))
    .put("participant_members", JSONArray(participants.map {
        JSONObject().put("id", it.id).put("display_name", it.displayName).put("handle", it.handle)
    }))
    .put("latest_message", latestMessage?.json())
    .put("attribution", attribution)

internal fun Notification.json() = JSONObject()
    .put("id", id)
    .put("kind", kind)
    .put("actor_member_id", actorMemberId)
    .put("read", read)
    .put("content_id", contentId)
    .put("comment_id", commentId)
    .put("chat_id", chatId)
    .put("message_id", messageId)
    .put("created_at", createdAt)
    .put("actor_member", actor?.let {
        JSONObject().put("id", it.id).put("display_name", it.displayName).put("handle", it.handle)
    })
    .put("target_label", targetLabel)
    .put("preview", preview)
