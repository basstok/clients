package com.basstok.app.api

import com.basstok.app.AndroidPhoneChallenge
import com.basstok.app.AppLocalization
import com.basstok.app.AndroidPhoneDeviceProof
import com.basstok.app.BasstokHostingOrigin
import com.basstok.app.PhoneCodeOperation
import com.basstok.app.PhoneCodeRequest
import com.basstok.app.PhoneRecoveryAccount
import com.basstok.app.PhoneRecoveryProof
import com.basstok.app.androidPhoneCodeAuthorization
import com.basstok.app.localized

import android.net.TrafficStats
import com.basstok.app.model.*
import java.io.ByteArrayOutputStream
import java.io.BufferedReader
import java.io.File
import java.io.FileInputStream
import java.io.InputStream
import java.io.InputStreamReader
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.security.SecureRandom
import java.security.MessageDigest
import java.util.UUID
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.resume
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ThreadContextElement
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

class ApiFailure(
    val status: Int, val code: String, val retryable: Boolean, message: String,
    val retryAfterSeconds: Long? = null,
) : Exception(message)
data class OriginSession(val origin: String, val token: String)
internal data class SessionAuthenticationContext(val accountId: String, val origin: String) {
    fun validatePermanent(context: JSONObject) {
        require(sessionAuthenticationContext(context) == this) { localized("Unexpected community address.") }
    }
}

internal fun sessionAuthenticationContext(context: JSONObject): SessionAuthenticationContext {
    val accountId = context.opt("account_id")
    require(accountId is String && accountId.isNotBlank()) { localized("Unexpected community address.") }
    val origin = context.getString("authentication_origin")
    require(com.basstok.app.httpsAuthenticationOrigin(origin) != null) { localized("Invalid community address.") }
    return SessionAuthenticationContext(accountId, origin)
}

data class AssetPlayback(
    val url: String,
    val headers: Map<String, String>,
    val credential: OriginSession?,
)
data class ForegroundSignal(val type: String, val cursor: String?)

// Android traffic accounting is thread-local; coroutine suspension must restore
// the worker's prior tag and reapply ours on whichever worker resumes the I/O.
private object NetworkTrafficTag : ThreadContextElement<Int>, AbstractCoroutineContextElement(Key) {
    object Key : CoroutineContext.Key<NetworkTrafficTag>
    override fun updateThreadContext(context: CoroutineContext): Int =
        TrafficStats.getThreadStatsTag().also { TrafficStats.setThreadStatsTag(0x4253544b) }
    override fun restoreThreadContext(context: CoroutineContext, oldState: Int) {
        TrafficStats.setThreadStatsTag(oldState)
    }
}

internal const val MaximumMemberSearchQueryBytes = 256
// Retain at most one complete UTF-8 code point beyond the request limit so
// the field can present an honest over-limit state without retaining a paste.
internal const val MaximumResidentMemberSearchQueryBytes =
    MaximumMemberSearchQueryBytes + 4
private const val MaximumMemberIdentityBytes = 128
private const val MaximumMemberDisplayNameBytes = 256

internal data class BoundedMemberSearchQueryInput(
    val displayQuery: String,
    val normalizedQuery: String,
    val tooLong: Boolean,
)

private data class BoundedUtf8Prefix(val end: Int, val tooLong: Boolean)

private fun isAsciiWhitespace(value: Char): Boolean =
    value.code == 0x20 || value.code in 0x09..0x0d

private fun boundedUtf8Prefix(
    value: String,
    start: Int,
    end: Int,
    maximumBytes: Int,
): BoundedUtf8Prefix {
    var position = start
    var bytes = 0
    while (position < end) {
        val character = value[position]
        val (width, characters) = when {
            character.code <= 0x7f -> 1 to 1
            character.code <= 0x7ff -> 2 to 1
            Character.isHighSurrogate(character) && position + 1 < end &&
                Character.isLowSurrogate(value[position + 1]) -> 4 to 2
            Character.isHighSurrogate(character) || Character.isLowSurrogate(character) ->
                1 to 1
            else -> 3 to 1
        }
        bytes += width
        position += characters
        if (bytes > maximumBytes) return BoundedUtf8Prefix(position, tooLong = true)
    }
    return BoundedUtf8Prefix(end, tooLong = false)
}

internal fun boundedMemberSearchQueryInput(value: String): BoundedMemberSearchQueryInput {
    var start = 0
    while (start < value.length && isAsciiWhitespace(value[start])) ++start
    var end = value.length
    while (end > start && isAsciiWhitespace(value[end - 1])) --end

    val normalizedPrefix = boundedUtf8Prefix(
        value, start, end, MaximumMemberSearchQueryBytes,
    )
    if (normalizedPrefix.tooLong) {
        val query = value.substring(start, normalizedPrefix.end)
        check(
            query.toByteArray(Charsets.UTF_8).size <=
                MaximumResidentMemberSearchQueryBytes,
        )
        return BoundedMemberSearchQueryInput(
            displayQuery = query,
            normalizedQuery = query,
            tooLong = true,
        )
    }

    val normalized = if (start == end) "" else value.substring(start, end)
    val rawPrefix = boundedUtf8Prefix(
        value, 0, value.length, MaximumResidentMemberSearchQueryBytes,
    )
    return BoundedMemberSearchQueryInput(
        displayQuery = if (rawPrefix.tooLong) normalized else value,
        normalizedQuery = normalized,
        tooLong = false,
    )
}

internal fun validatedMemberSearchQuery(value: String): String {
    val admitted = boundedMemberSearchQueryInput(value)
    require(admitted.normalizedQuery.isNotEmpty() && !admitted.tooLong) {
        localized("Member search query must contain 1 to 256 meaningful bytes.")
    }
    return admitted.normalizedQuery
}

internal fun validMemberIdentity(value: String): Boolean =
    value.isNotEmpty() && value != "index" &&
        value.length <= MaximumMemberIdentityBytes &&
        value.all { character ->
            character in 'a'..'z' || character in 'A'..'Z' ||
                character in '0'..'9' || character == '-' ||
                character == '_' || character == '.'
        }

private fun meaningfulMemberDisplayName(value: String): Boolean =
    value.isNotEmpty() &&
        !boundedUtf8Prefix(
            value, 0, value.length, MaximumMemberDisplayNameBytes,
        ).tooLong &&
        value.any { character -> !isAsciiWhitespace(character) }

private fun memberSearchParticipant(value: JSONObject): Participant {
    val id = value.getString("id")
    val displayName = value.getString("display_name")
    require(validMemberIdentity(id)) {
        localized("Basstok returned an invalid Member search identity.")
    }
    require(meaningfulMemberDisplayName(displayName)) {
        localized("Basstok returned an invalid Member search display name.")
    }
    return Participant(id, displayName)
}

internal fun decodeMemberSearchPage(
    value: JSONObject,
    requestedOffset: Long,
    requestedLimit: Int,
): Page<Participant> {
    require(requestedOffset >= 0)
    require(requestedLimit in 1..50)
    val items = value.getJSONArray("items")
    require(items.length() <= requestedLimit) {
        localized("Basstok returned too many Member search results.")
    }
    val nextOffset = when {
        !value.has("next_offset") -> null
        value.isNull("next_offset") -> throw IllegalArgumentException(
            localized("Basstok returned an invalid Member search continuation."),
        )
        else -> value.requiredLong("next_offset", minimum = 0)
    }
    require(nextOffset == null || nextOffset > requestedOffset) {
        localized("Basstok returned an invalid Member search continuation.")
    }
    return Page(
        buildList(items.length()) {
            repeat(items.length()) {
                add(memberSearchParticipant(items.getJSONObject(it)))
            }
        },
        nextOffset,
    )
}

internal data class ValidatedAssetUploadAdmission(
    val uploadId: String,
    val assetId: String,
    val partSize: Long,
    val partCount: Int,
    val uploadedParts: Set<Int>,
    val completed: Boolean,
)

internal fun validateAssetUploadAdmission(
    admission: JSONObject,
    expectedSize: Long,
): ValidatedAssetUploadAdmission {
    val uploadId = admission.getString("id")
    val assetId = admission.getString("asset_id")
    require(uploadId.isNotEmpty() && uploadId != "index" &&
        uploadId.toByteArray(Charsets.UTF_8).size <= 256 &&
        assetId.isNotEmpty() && assetId != "index" &&
        assetId.toByteArray(Charsets.UTF_8).size <= 256) {
        localized("Object Storage returned an invalid upload admission.")
    }
    val partSize = admission.requiredLong("part_size", minimum = 1)
    require(expectedSize > 0 && partSize <= Int.MAX_VALUE.toLong()) {
        localized("Object Storage returned an invalid upload part size.")
    }
    val partCount = ((expectedSize - 1) / partSize) + 1
    require(partCount <= 4_096) { localized("This attachment needs too many upload parts.") }
    val completed = admission.requiredBoolean("completed")
    require(!admission.requiredBoolean("aborted")) {
        localized("Object Storage returned an aborted upload admission.")
    }
    val values = admission.getJSONArray("uploaded_parts")
    val uploadedParts = buildSet {
        repeat(values.length()) {
            val part = values.requiredInt(it, minimum = 1)
            require(part.toLong() <= partCount) {
                localized("Object Storage returned an out-of-range upload part.")
            }
            require(add(part)) {
                localized("Object Storage returned a duplicate upload part.")
            }
        }
    }
    return ValidatedAssetUploadAdmission(
        uploadId = uploadId,
        assetId = assetId,
        partSize = partSize,
        partCount = partCount.toInt(),
        uploadedParts = uploadedParts,
        completed = completed,
    )
}

internal fun accountForContext(
    accountId: String,
    response: JSONObject,
): Account {
    require(accountId.isNotEmpty())
    val account = account(response)
    require(account.id == accountId) {
        localized("Basstok returned conflicting Account identities.")
    }
    return account
}

private val random = SecureRandom()
internal fun newSessionToken(): String = ByteArray(32).also(random::nextBytes)
    .joinToString("") { "%02x".format(it.toInt() and 0xff) }

class BasstokApi(
    val baseUrl: String,
    admittedSession: OriginSession? = null,
    private val onUnauthorized: suspend (OriginSession) -> Unit = {},
    private val connectTimeoutMillis: Int = 15_000,
    private val readTimeoutMillis: Int = 30_000,
) {
    // One client owns one immutable authorization identity. Replacing the
    // application's session replaces the client; a suspended request can
    // therefore never borrow a later principal when its connection opens.
    private val session = admittedSession?.takeIf { it.origin == baseUrl }

    private data class OpenedConnection(
        val connection: HttpURLConnection,
        val credential: OriginSession?,
    )

    internal fun sameNewsAuthority(other: BasstokApi) = baseUrl == other.baseUrl && session == other.session

    private fun hasMatchingSession(): Boolean = session != null

    suspend fun context(): String = request("/api/v1/context").getString("account_id")
    suspend fun account(id: String): Account = accountForContext(
        id,
        request("/api/v1/account", auth = hasMatchingSession()),
    )
    suspend fun replaceAccountAudience(label: SystemLabel?) = account(
        request(
            "/api/v1/account/audience",
            method = "PUT",
            body = JSONObject().put("label", label?.wire ?: JSONObject.NULL),
            auth = true,
        ),
    )
    data class SessionState(val memberId: String, val admitted: Boolean)
    suspend fun sessionState(): SessionState = request("/api/v1/auth/session", auth = true).let {
        sessionPrincipal(it)
    }
    private fun sessionPrincipal(value: JSONObject): SessionState =
        SessionState(value.getString("member_id"), value.get("admitted") as Boolean)
    suspend fun sessionMember(): String = sessionState().memberId
    internal suspend fun nativeAppChallenge(): com.basstok.app.NativeAppChallenge =
        request("/api/v1/auth/app/challenge", method = "POST", auth = true, body = JSONObject().put("platform", "android")).let {
            com.basstok.app.NativeAppChallenge(it.getString("challenge"), it.getLong("expires_at"), it.getLong("android_project_number"))
        }
    internal suspend fun verifyNativeApp(challenge: String, token: String): SessionState =
        request("/api/v1/auth/app/verify", method = "POST", auth = true,
            body = JSONObject().put("platform", "android").put("challenge", challenge).put("token", token)).let {
            sessionPrincipal(it)
        }
    suspend fun managedAccount() = account(request("/api/v1/account/management", auth = true))

    // Existing human session only.
    internal suspend fun channelStatistics() = decodeChannelStatistics(
        request("/api/v1/account/statistics", auth = true, maximumResponseBytes = 256 * 1024),
    )
    suspend fun setNotificationsPaused(paused: Boolean) = account(
        request("/api/v1/account/notifications", method = "PUT", body = JSONObject().put("paused", paused), auth = true))
    suspend fun communityEmail(): CommunityEmail = communityEmail(request("/api/v1/account/email", auth = true))
    internal suspend fun dnsClaims(): List<DnsClaim> = dnsClaims(dnsResponse(requestPayload(
        "/api/v1/account/dns/claims", emptyMap(), "GET", null, true, true, null).toString(Charsets.UTF_8)))
    internal suspend fun checkEmailDns(claim: DnsClaim, record: EmailDnsRecord): EmailDnsObservation =
        EmailDnsObservation.parse(request("/api/v1/account/email/dns-check", method = "POST",
            body = record.requestBody(claim), auth = true))
    internal suspend fun dnsState(): DnsState {
        suspend fun read(path: String) = dnsResponse(requestPayload(path, emptyMap(), "GET", null, true, true, null).toString(Charsets.UTF_8))
        val claims = dnsClaims()
        val response = read("/api/v1/account/dns/zones")
        val servers = response.getJSONArray("native_nameservers")
        val zones = response.getJSONArray("zones")
        require(servers.length() <= 8 && zones.length() <= 4)
        return DnsState(claims, List(servers.length()) { servers.getString(it) }, List(zones.length()) { dnsZone(zones.getJSONObject(it)) })
    }
    internal suspend fun domainAvailability(domain: String): DomainAvailability {
        require(dnsName(domain) && domain.length <= 253)
        return domainAvailability(dnsResponse(requestPayload("/api/v1/account/domains/availability",
            mapOf("domain" to domain), "GET", null, true, true, null).toString(Charsets.UTF_8)), domain)
    }
    private fun cloudflarePath(claim: DnsClaim) = "/api/v1/account/dns/claims/${cloudflareClaimId(claim.id)}/cloudflare"
    internal suspend fun cloudflareStatus(claim: DnsClaim): CloudflareStatus = cloudflareStatus(
        dnsResponse(requestPayload(cloudflarePath(claim), emptyMap(), "GET", null, true, true, null).toString(Charsets.UTF_8)))
    internal suspend fun beginCloudflare(claim: DnsClaim): CloudflareStart = cloudflareStart(dnsResponse(requestPayload(
        cloudflarePath(claim), emptyMap(), "POST", cloudflareGeneration(claim), true, true, null).toString(Charsets.UTF_8)))
    internal suspend fun completeCloudflare(claim: DnsClaim, authorizationId: String) {
        request(cloudflarePath(claim) + "/complete", method = "POST", auth = true,
            body = JSONObject().put("authorization_id", cloudflareAttemptId(authorizationId)))
    }
    internal suspend fun verifyCloudflare(claim: DnsClaim): DnsClaimState {
        val response = dnsResponse(requestPayload(cloudflarePath(claim) + "/verify", emptyMap(), "POST",
            cloudflareGeneration(claim), true, true, null).toString(Charsets.UTF_8))
        return dnsClaims(response).single { it.id == claim.id && it.generation == claim.generation }.state
    }
    internal suspend fun disconnectCloudflare(claim: DnsClaim) {
        request(cloudflarePath(claim), method = "DELETE", auth = true)
    }
    internal suspend fun inspectCloudflareDns(claim: DnsClaim): CloudflareDnsInspection = cloudflareDnsInspection(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/records", emptyMap(), "POST",
            cloudflareGeneration(claim), true, true, null).toString(Charsets.UTF_8)), claim)
    internal suspend fun previewCloudflareNativeDns(claim: DnsClaim): CloudflareNativePreview = cloudflareNativePreview(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/native-preview", emptyMap(), "POST",
            cloudflareGeneration(claim), true, true, null).toString(Charsets.UTF_8)), claim)
    internal suspend fun prepareCloudflareNativeDns(claim: DnsClaim, preview: CloudflareNativePreview) {
        require(preview.zone.id == claim.id && preview.zone.generation == claim.generation &&
            preview.sourceRevision.matches(Regex("[0-9a-f]{64}")))
        val response = dnsResponse(requestPayload(cloudflarePath(claim) + "/native-prepare", emptyMap(), "POST",
            cloudflareGeneration(claim).put("source_revision", preview.sourceRevision), true, true, null).toString(Charsets.UTF_8))
        require(dnsZone(response) == preview.zone)
    }
    internal suspend fun assignCloudflareDns(claim: DnsClaim, record: CloudflareDnsRecord): CloudflareDnsInspection = cloudflareDnsInspection(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/records/assign", emptyMap(), "POST",
            cloudflareGeneration(claim).put("record", record.json()), true, true, null).toString(Charsets.UTF_8)), claim)
    internal suspend fun releaseCloudflareDns(claim: DnsClaim, assignmentId: String): CloudflareDnsInspection = cloudflareDnsInspection(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/records/release", emptyMap(), "POST",
            cloudflareGeneration(claim).put("assignment_id", cloudflareClaimId(assignmentId)), true, true, null).toString(Charsets.UTF_8)), claim)

    internal suspend fun updateCloudflareDns(claim: DnsClaim, assignment: CloudflareDnsAssignment, record: CloudflareDnsRecord): CloudflareDnsInspection = cloudflareDnsInspection(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/records/update", emptyMap(), "POST", cloudflareGeneration(claim)
            .put("assignment_id", cloudflareClaimId(assignment.id)).put("revision", java.math.BigInteger(assignment.revision.toString()))
            .put("record", record.json()), true, true, null).toString(Charsets.UTF_8)), claim)

    internal suspend fun deleteCloudflareDns(claim: DnsClaim, assignment: CloudflareDnsAssignment): CloudflareDnsInspection = cloudflareDnsInspection(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/records/delete", emptyMap(), "POST",
            cloudflareGeneration(claim).put("assignment_id", assignment.id).put("revision", java.math.BigInteger(assignment.revision.toString())),
            true, true, null).toString(Charsets.UTF_8)), claim)
    internal suspend fun reconcileCloudflareDns(claim: DnsClaim, assignment: CloudflareDnsAssignment): CloudflareDnsInspection = cloudflareDnsInspection(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/records/reconcile", emptyMap(), "POST", cloudflareGeneration(claim)
            .put("assignment_id", cloudflareClaimId(assignment.id)).put("update_id", cloudflareClaimId(requireNotNull(assignment.pendingUpdate).id)),
            true, true, null).toString(Charsets.UTF_8)), claim)

    internal suspend fun createCloudflareDns(claim: DnsClaim, record: CloudflareDnsRecordInput): CloudflareDnsInspection {
        record.validated(claim.apex)
        require(!(record.type == "NS" && record.name == claim.apex))
        return cloudflareDnsInspection(dnsResponse(requestPayload(cloudflarePath(claim) + "/records/create", emptyMap(), "POST",
            cloudflareGeneration(claim).put("record", record.json()), true, true, null).toString(Charsets.UTF_8)), claim)
    }
    internal suspend fun reconcileCloudflareCreation(claim: DnsClaim, creation: CloudflareDnsCreation): CloudflareDnsInspection = cloudflareDnsInspection(
        dnsResponse(requestPayload(cloudflarePath(claim) + "/records/reconcile-creation", emptyMap(), "POST",
            cloudflareGeneration(claim).put("creation_id", cloudflareClaimId(creation.id)), true, true, null).toString(Charsets.UTF_8)), claim)
    private fun cloudflareGeneration(claim: DnsClaim): JSONObject {
        require(claim.generation > 0uL)
        return JSONObject().put("generation", java.math.BigInteger(claim.generation.toString()))
    }
    internal suspend fun createDnsClaim(apex: String) {
        require(apex.length in 3..245 && dnsName(apex))
        request("/api/v1/account/dns/claims", method = "POST", body = JSONObject().put("apex", apex), auth = true)
    }
    internal suspend fun verifyDnsClaim(claim: DnsClaim) {
        request("/api/v1/account/dns/claims/${BasstokEndpoint.pathSegment(claim.id)}/verify", method = "POST",
            body = JSONObject().put("generation", java.math.BigInteger(claim.generation.toString())), auth = true)
    }

    internal suspend fun cancelDnsClaim(claim: DnsClaim) {
        require(claim.generation > 0uL && claim.state in listOf(DnsClaimState.Pending, DnsClaimState.Verified))
        val response = request("/api/v1/account/dns/claims/${BasstokEndpoint.pathSegment(claim.id)}/cancel", method = "POST",
            body = JSONObject().put("generation", java.math.BigInteger(claim.generation.toString())), auth = true)
        require(dnsClaims(response).none { it.id == claim.id })
    }
    internal suspend fun saveDns(draft: DnsDraft) {
        val path = if (draft.publication) "claims/${BasstokEndpoint.pathSegment(draft.id)}/prepare" else "zones/${BasstokEndpoint.pathSegment(draft.id)}/records"
        request("/api/v1/account/dns/$path", method = if (draft.publication) "POST" else "PUT", body = draft.body(), auth = true)
    }
    internal suspend fun publishDns(zone: DnsZone) {
        require(zone.hosting == DnsHosting.Native)
        val body = dnsRecordsBody("generation", zone.generation, zone.records)
        request("/api/v1/account/dns/claims/${BasstokEndpoint.pathSegment(zone.id)}/native", method = "POST", body = body, auth = true)
    }
    suspend fun checkCommunityEmail(input: CommunityEmailInput) {
        val result = request("/api/v1/account/email/verify", method = "POST", body = input.requestBody(), auth = true)
        require(result.requiredBoolean("verified")) { localized("Email verification did not succeed.") }
    }
    suspend fun saveCommunityEmail(input: CommunityEmailInput): CommunityEmail = communityEmail(
        request("/api/v1/account/email", method = "PUT", body = input.requestBody(), auth = true),
    )
    suspend fun accountStorage(): AccountStorage = accountStorage(
        request("/api/v1/account/storage", auth = true),
    )
    suspend fun checkAccountStorage(input: CustomerStorageInput) {
        val result = request("/api/v1/account/storage/verify", method = "POST", body = input.requestBody(), auth = true)
        require(result.requiredBoolean("verified")) { localized("Bucket verification did not succeed.") }
    }
    suspend fun activateAccountStorage(input: CustomerStorageInput): AccountStorage = accountStorage(
        request("/api/v1/account/storage/activate", method = "POST", body = input.requestBody(), auth = true),
    )
    suspend fun resumeAccountStorage(): AccountStorage = accountStorage(
        request("/api/v1/account/storage/resume", method = "POST", auth = true),
    )
    // Admission is not physical completion.
    suspend fun deleteAccount(name: String) {
        val result = request("/api/v1/account", method = "DELETE", body = JSONObject().put("confirmation_name", name), auth = true, expectedStatus = 202)
        check(result.getString("status") == "deleting")
    }
    suspend fun renameAccount(name: String) = account(request("/api/v1/account", method = "PUT", body = JSONObject().put("name", name), auth = true))
    suspend fun members(offset: Long = 0) = page(request("/api/v1/members", pageQuery(offset, 50), auth = true), ::member)
    suspend fun readMember(id: String): Member = member(
        request("/api/v1/members/${BasstokEndpoint.pathSegment(id)}", auth = hasMatchingSession()),
    )
    suspend fun memberPosts(id: String, offset: Long = 0) = page(
        request("/api/v1/members/${BasstokEndpoint.pathSegment(id)}/posts", pageQuery(offset, 20), auth = hasMatchingSession()), ::contentSummary,
    ).also { require(it.items.size <= 20) }
    suspend fun memberComments(id: String, offset: Long = 0) = page(
        request("/api/v1/members/${BasstokEndpoint.pathSegment(id)}/comments", pageQuery(offset, 20), auth = hasMatchingSession()), ::authoredComment,
    ).also { require(it.items.size <= 20) }
    suspend fun officialApps(): ManagedAppCatalog = managedAppCatalog(
        request("/api/v1/apps", auth = true),
    )
    suspend fun setOfficialApp(app: ManagedApp, installed: Boolean, welcomeMessage: String?) {
        request(
            "/api/v1/apps/${BasstokEndpoint.pathSegment(app.id)}",
            method = "PUT", auth = true, expectBody = false,
            body = JSONObject().put("enabled", installed).put("scope", app.scope)
                .put("content_label_id", app.contentLabelId)
                .apply { if (welcomeMessage != null) put("welcome_message", welcomeMessage) },
        )
    }
    suspend fun signOut() { request("/api/v1/auth/session", method = "DELETE", auth = true, expectBody = false) }

    internal suspend fun authenticationClient(authenticated: Boolean = false): BasstokApi {
        val origin = request("/api/v1/context").getString("authentication_origin")
        require(com.basstok.app.managedAuthenticationOrigin(origin) != null) {
            localized("This community does not support Android passkeys.")
        }
        if (authenticated) {
            require(session != null && session.origin == origin) {
                localized("Open Account security at {0} using this account’s saved session. Access cannot be transferred from another address.", origin)
            }
            return BasstokApi(origin, admittedSession = session, onUnauthorized = onUnauthorized)
        }
        return BasstokApi(origin)
    }

    internal suspend fun sessionAuthenticationClient(): BasstokApi {
        val context = sessionAuthenticationContext(request("/api/v1/context"))
        val client = BasstokApi(context.origin)
        if (context.origin != baseUrl) {
            context.validatePermanent(client.request("/api/v1/context"))
        }
        return client
    }

    internal suspend fun passkeyOptions(action: com.basstok.app.PasskeyAction, body: JSONObject, signer: String? = null): JSONObject =
        request("/api/v1/auth/${action.route}/options", method = "POST", body = body,
            auth = action == com.basstok.app.PasskeyAction.Add, expectedStatus = 200, passkeySigner = signer)

    internal suspend fun completePasskey(action: com.basstok.app.PasskeyAction, body: JSONObject, signer: String? = null): OriginSession? {
        val signingIn = action == com.basstok.app.PasskeyAction.SignIn
        val result = request("/api/v1/auth/${action.route}/complete", method = "POST", body = body,
            auth = action == com.basstok.app.PasskeyAction.Add,
            expectBody = signingIn, expectedStatus = if (signingIn) 200 else 204, passkeySigner = signer)
        if (!signingIn) return null
        return sessionResult(result, baseUrl, body)
    }

    private fun sessionResult(result: JSONObject, origin: String, body: JSONObject): OriginSession {
        val token = result.getString("session_token")
        require(token.matches(Regex("[0-9a-f]{64}")) && token == body.getString("completion_token")) { localized("Invalid session response.") }
        return OriginSession(origin, token)
    }

    internal suspend fun join(body: JSONObject, create: Boolean): OriginSession {
        val result = request(if (create) "/api/v1/basstoks" else "/api/v1/auth/join",
            method = "POST", body = body, expectedStatus = 200)
        val origin = if (create) result.getString("origin") else baseUrl
        if (create) {
            val hostname = body.optString("hostname", "")
            require(com.basstok.app.managedAuthenticationOrigin(origin) == origin && origin != "https://basstok.com" &&
                (hostname.isEmpty() || origin == "https://$hostname")) { localized("Unexpected account address.") }
        }
        return sessionResult(result, origin, body)
    }

    internal suspend fun androidPhoneChallenge(keyId: String?, requestHash: String): AndroidPhoneChallenge {
        check(baseUrl == BasstokHostingOrigin)
        val body = JSONObject().put("platform", "android").put("request_hash", requestHash)
        keyId?.let { body.put("key_id", it) }
        val result = request("/api/v1/auth/phone-device/challenge", method = "POST", expectedStatus = 200, body = body)
        return AndroidPhoneChallenge(result.getString("challenge"), result.get("registered") as Boolean,
            result.getLong("android_project_number"), result.getLong("expires_at"))
    }

    private fun phoneDeviceProofBody(proof: AndroidPhoneDeviceProof): JSONObject {
        val proofBody = JSONObject().put("challenge", proof.challenge).put("key_id", proof.keyId)
            .put("integrity_token", proof.integrityToken).put("signature", proof.signature)
        proof.attestationChain?.let { proofBody.put("attestation_chain", JSONArray(it)) }
        return proofBody
    }

    internal suspend fun requestPhoneRecovery(input: PhoneCodeRequest, proof: AndroidPhoneDeviceProof): PhoneRecoveryProof {
        check(baseUrl == BasstokHostingOrigin && input.operation == PhoneCodeOperation.Recover)
        val proofBody = phoneDeviceProofBody(proof)
        val body = JSONObject().put("phone_number", input.number).put("completion_token", input.binding)
            .put("voice_caller_id_consent", input.voiceCallerIdConsent).put("android_device_proof", proofBody)
        require(body.toString().toByteArray(Charsets.UTF_8).size <= 65_536)
        val result = request(input.operation.path, method = "POST", expectedStatus = 202, body = body)
        require(result.getLong("expires_at") > 0)
        return PhoneRecoveryProof(result.getString("verification_id"), input.binding)
    }

    // The server admits this only for the current sponsored creator and exact
    // already-verified number. No general signed-in Android verification path.
    internal suspend fun requestSponsoredCallerId(input: PhoneCodeRequest, proof: AndroidPhoneDeviceProof): MemberPhone {
        require(input.operation == PhoneCodeOperation.VerifyMember && input.voiceCallerIdConsent &&
            session?.token == input.binding)
        val proofBody = phoneDeviceProofBody(proof)
        val body = JSONObject().put("phone_number", input.number).put("channel", "sms")
            .put("voice_caller_id_consent", true).put("android_device_proof", proofBody)
        require(body.toString().toByteArray(Charsets.UTF_8).size <= 65_536)
        return com.basstok.app.model.accountPhone(request(input.operation.path, method = "POST", auth = true, body = body))
            .also { response ->
                val pending = requireNotNull(response.pending)
                require(pending.phoneNumber == input.number && pending.verificationId.length in 1..128)
            }
    }

    internal suspend fun completeSponsoredCallerId(verificationId: String, code: String): MemberPhone {
        require(verificationId.length in 1..128 && validSponsoredCallerIdCode(code))
        return com.basstok.app.model.accountPhone(request("/api/v1/member-access/phone/verification/complete",
            method = "POST", auth = true, body = JSONObject().put("verification_id", verificationId).put("code", code)))
    }

    // All operations are hosting-only,
    // anonymous and require the exact completion secret from the code request.
    internal suspend fun verifyPhoneRecovery(proof: PhoneRecoveryProof, code: String): List<PhoneRecoveryAccount> {
        check(baseUrl == BasstokHostingOrigin)
        require(code.matches(Regex("[0-9]{5,6}")))
        val accounts = request("/api/v1/auth/phone-recovery/verify", method = "POST", expectedStatus = 200,
            body = phoneRecoveryInput(proof).put("code", code)).getJSONArray("accounts")
        require(accounts.length() <= 48)
        return List(accounts.length()) { index ->
            val item = accounts.getJSONObject(index)
            PhoneRecoveryAccount(item.get("account_id") as String, item.get("hostname") as String)
        }.also { matches ->
            require(matches.map { it.id }.toSet().size == matches.size)
            require(matches.map { it.origin }.toSet().size == matches.size)
        }
    }

    internal suspend fun recoverPhoneSession(proof: PhoneRecoveryProof, account: PhoneRecoveryAccount): OriginSession {
        check(baseUrl == BasstokHostingOrigin)
        val body = phoneRecoveryInput(proof).put("account_id", account.id)
        val result = request("/api/v1/auth/phone-recovery/session", method = "POST", expectedStatus = 200, body = body)
        require(result.get("origin") == account.origin) { localized("Unexpected account address.") }
        return sessionResult(result, account.origin, body)
    }

    internal suspend fun createPhoneAccount(proof: PhoneRecoveryProof): OriginSession {
        check(baseUrl == BasstokHostingOrigin)
        return join(JSONObject().put("completion_token", proof.completion)
            .put("phone_verification_id", proof.verificationId).put("privacy", "private"), create = true)
    }

    private fun phoneRecoveryInput(proof: PhoneRecoveryProof) =
        JSONObject().put("verification_id", proof.verificationId).put("completion_token", proof.completion)

    internal suspend fun requestEmailSignIn(email: String, completion: String) {
        request("/api/v1/auth/email-sign-in/request", method = "POST", expectedStatus = 202,
            expectBody = false, body = JSONObject().put("email", email).put("completion_token", completion))
    }

    internal suspend fun completeFounder(completion: String): OriginSession {
        val body = JSONObject().put("completion_token", completion)
        return sessionResult(request("/api/v1/auth/founder/complete", method = "POST",
            body = body, expectedStatus = 200), baseUrl, body)
    }

    internal suspend fun completeEmailSignIn(token: String, completion: String): OriginSession {
        val body = JSONObject().put("token", token).put("completion_token", completion)
        return sessionResult(request("/api/v1/auth/email-sign-in/complete", method = "POST",
            body = body, expectedStatus = 200), baseUrl, body)
    }

    suspend fun requestRecovery(email: String) {
        request("/api/v1/auth/recovery/request", method = "POST",
            body = JSONObject().put("email", email), expectBody = false, expectedStatus = 202)
    }

    suspend fun verifyRecoveryEmail(email: String, activateManager: Boolean = false) {
        request("/api/v1/auth/recovery-email/verification", method = "POST", auth = true,
            body = JSONObject().put("email", email).put("activate_manager", activateManager), expectBody = false, expectedStatus = 202)
    }
    suspend fun accountSafety() = com.basstok.app.model.accountSafety(
        request("/api/v1/member-access/safety", auth = true),
    )
    internal suspend fun accountPlan(action: AccountPlanAction = AccountPlanAction.Load): AccountPlan {
        val response = when (action) {
            AccountPlanAction.Load -> request("/api/v1/account/plan", auth = true)
            AccountPlanAction.Refresh -> request("/api/v1/account/plan/google", method = "POST", auth = true, body = JSONObject())
            is AccountPlanAction.Verify -> request("/api/v1/account/plan/google", method = "POST", auth = true,
                body = JSONObject().put("purchase_token", action.purchaseToken))
        }
        return com.basstok.app.model.accountPlan(response)
    }

    internal suspend fun accountPhoneNumber(action: AccountPhoneNumberAction): AccountPhoneNumber {
        val path = "/api/v1/account/phone-number"
        val response = when (action) {
            AccountPhoneNumberAction.Load -> request(path, auth = true)
            is AccountPhoneNumberAction.SetUp -> request("$path/ensure", method = "POST", auth = true,
                body = JSONObject().put("release_on_expiry", true).putOpt("setup_token", action.token))
            AccountPhoneNumberAction.CheckSetup -> request("$path/ensure", method = "POST", auth = true, body = JSONObject())
            is AccountPhoneNumberAction.SetFaxDetection -> request("$path/fax-detection", method = "PUT", auth = true,
                body = JSONObject().put("number", action.number).put("enabled", action.enabled),
                expectedStatus = 200, maximumResponseBytes = 8 * 1024)
        }
        return com.basstok.app.model.accountPhoneNumber(response).also { number ->
            if (action is AccountPhoneNumberAction.SetFaxDetection) {
                // A legacy status can be read, but it cannot acknowledge a consent write.
                require(number.number == action.number &&
                    response.has("automatic_fax_detection_enabled") &&
                    number.automaticFaxDetectionEnabled == action.enabled)
            }
        }
    }

    suspend fun accountPhone(action: AccountPhoneAction = AccountPhoneAction.Load): MemberPhone {
        val response = when (action) {
            AccountPhoneAction.Load -> request("/api/v1/member-access/phone", auth = true)
            is AccountPhoneAction.Request -> {
                require(validPhoneNumber(action.number))
                androidPhoneCodeAuthorization()
            }
            is AccountPhoneAction.Complete -> {
                require(action.verificationId.isNotEmpty() && validPhoneCode(action.code))
                request("/api/v1/member-access/phone/verification/complete", method = "POST", auth = true,
                    body = JSONObject().put("verification_id", action.verificationId).put("code", action.code))
            }
            AccountPhoneAction.Remove -> request("/api/v1/member-access/phone", method = "DELETE", auth = true)
        }
        return com.basstok.app.model.accountPhone(response)
    }
    suspend fun acceptTerms(version: String) {
        request("/api/v1/member-access/terms", method = "PUT", body = JSONObject().put("version", version), auth = true, expectBody = false)
    }
    suspend fun updateAccountName(displayName: String) {
        request("/api/v1/member-access/name", method = "PUT", body = JSONObject().put("display_name", displayName),
            auth = true, expectBody = false, expectedStatus = 204)
    }
    suspend fun blockMember(member: MemberIdentity, blocked: Boolean = true) {
        request("/api/v1/member-access/blocked-members/${BasstokEndpoint.pathSegment(member.memberId)}",
            query = mapOf("peer_account_id" to member.accountId),
            method = if (blocked) "PUT" else "DELETE", auth = true, expectBody = false)
    }
    suspend fun report(kind: SafetySubjectKind, id: String, parentId: String? = null, reason: String = "Other",
                       chatOwnerAccountId: String? = null) {
        request(
            "/api/v1/safety-reports", method = "POST", auth = true, expectBody = false,
            body = JSONObject().put("id", UUID.randomUUID().toString()).put("subject_kind", kind.name)
                .put("subject_id", id).put("parent_id", parentId).put("reason", reason)
                .put("chat_owner_account_id", chatOwnerAccountId),
        )
    }
    suspend fun requestAccountDeletion() {
        request("/api/v1/member-access/deletion", method = "DELETE", auth = true, expectBody = false, expectedStatus = 204)
    }

    suspend fun labels(offset: Long = 0) = page(
        request(
            "/api/v1/labels",
            pageQuery(offset, 100),
            auth = hasMatchingSession(),
        ),
        ::label,
    )
    suspend fun searchMembers(
        text: String,
        offset: Long = 0,
        limit: Int = 20,
    ): Page<Participant> {
        require(offset >= 0) { localized("Member search offset must not be negative.") }
        require(limit in 1..50) { localized("Member search limit must be between 1 and 50.") }
        val query = validatedMemberSearchQuery(text)
        return decodeMemberSearchPage(
            value = request(
                "/api/v1/members/search",
                pageQuery(offset, limit) + mapOf("q" to query),
                auth = true,
            ),
            requestedOffset = offset,
            requestedLimit = limit,
        )
    }
    suspend fun replaceMemberRole(memberId: String, label: SystemLabel?) = member(
        request(
            "/api/v1/members/${BasstokEndpoint.pathSegment(memberId)}/role",
            method = "PUT",
            body = JSONObject().put("label", label?.wire ?: JSONObject.NULL),
            auth = true,
        ),
    )
    suspend fun setMemberSupporter(memberId: String, supporter: Boolean) = member(
        request(
            "/api/v1/members/${BasstokEndpoint.pathSegment(memberId)}/supporter",
            method = "PUT",
            body = JSONObject().put("supporter", supporter),
            auth = true,
        ),
    )
    suspend fun memberConnection(memberId: String): MemberConnection? = try {
        wireMemberConnection(
            request(
                "/api/v1/member-connections/${BasstokEndpoint.pathSegment(memberId)}",
                auth = true,
            ),
        )
    } catch (failure: ApiFailure) {
        if (failure.status == 404) null else throw failure
    }
    suspend fun requestMemberConnection(memberId: String) =
        wireMemberConnection(
            request(
                "/api/v1/member-connections/${BasstokEndpoint.pathSegment(memberId)}",
                method = "PUT",
                auth = true,
            ),
        )
    suspend fun acceptMemberConnection(memberId: String) =
        wireMemberConnection(
            request(
                "/api/v1/member-connections/${BasstokEndpoint.pathSegment(memberId)}/accept",
                method = "PUT",
                auth = true,
            ),
        )
    suspend fun removeMemberConnection(memberId: String) {
        request(
            "/api/v1/member-connections/${BasstokEndpoint.pathSegment(memberId)}",
            method = "DELETE",
            auth = true,
            expectBody = false,
        )
    }

    internal suspend fun newsToday(offset: Long) = request(
        "/api/v1/member-access/posts", pageQuery(offset, 20) + ("section" to "native"), auth = true,
    )

    internal suspend fun newsOfficialFollow(following: Boolean? = null) = request(
        "/api/v1/member-access/posts/official",
        method = if (following == null) "GET" else "PUT",
        body = following?.let { JSONObject().put("following", it) },
        auth = true,
    )

    internal suspend fun newsOfficialContext() = request("/api/v1/context", auth = false)

    internal suspend fun newsOfficialStories(offset: Long) = request(
        "/api/v1/contents", pageQuery(offset, 20) + mapOf("order" to "newest", "featured" to true),
        auth = false,
    )

    internal suspend fun newsImage(id: String, mediaType: String): ByteArray? {
        val metadata = asset(id)
        require(metadata.id == id && metadata.mediaType == mediaType && mediaType.startsWith("image/"))
        if (metadata.size !in 1L..(4L * 1024 * 1024)) return null
        return requestPayload(
            "/api/v1/assets/${BasstokEndpoint.pathSegment(id)}",
            emptyMap(), "GET", null, hasMatchingSession(), true, null,
        ).also { require(it.size.toLong() == metadata.size) }
    }

    internal suspend fun newsTopic(id: String) = request(
        "/api/v1/labels/${BasstokEndpoint.pathSegment(id)}", auth = hasMatchingSession(),
    )

    internal suspend fun newsPdf(id: String): ByteArray {
        val metadata = asset(id)
        require(metadata.id == id && metadata.mediaType == "application/pdf")
        require(metadata.size in 1L..(16L * 1024 * 1024))
        return requestPayload(
            "/api/v1/assets/${BasstokEndpoint.pathSegment(id)}",
            emptyMap(), "GET", null, hasMatchingSession(), true, null,
            maximumResponseBytes = metadata.size.toInt(),
        ).also { require(it.size.toLong() == metadata.size) }
    }

    // The private receipt route, never a general Chat Asset URL.
    internal suspend fun privateFaxPdf(receipt: PrivatePhoneReceipt.Fax): ByteArray {
        val metadata = receipt.document
        require(metadata.size in 1L..MaximumPrivateFaxPdfBytes.toLong())
        return requestPayload("/api/v1/phone-faxes/${BasstokEndpoint.pathSegment(receipt.id)}/document",
            emptyMap(), "GET", null, true, true, null, expectedStatus = 200,
            maximumResponseBytes = metadata.size.toInt()).also { bytes ->
            require(bytes.size.toLong() == metadata.size && MessageDigest.getInstance("SHA-256").digest(bytes)
                .joinToString("") { "%02x".format(it) } == metadata.sha256)
        }
    }

    internal suspend fun newsChannelStories(topic: String?, offset: Long) = request(
        "/api/v1/contents", pageQuery(offset, 20) + mapOf("label_id" to topic, "order" to "newest"),
        auth = hasMatchingSession(),
    )

    internal suspend fun newsWebsiteLinks() = requestArray("/api/v1/member-access/linked-websites", auth = true)

    internal suspend fun newsWebsiteDiscover(base: String) = request(
        "/api/v1/member-access/linked-websites/discover", method = "POST",
        body = JSONObject().put("base_url", base).put("name", ""), auth = true,
    )

    internal suspend fun newsWebsiteAdd(base: String, name: String) = request(
        "/api/v1/member-access/linked-websites", method = "POST",
        body = JSONObject().put("base_url", base).put("name", name), auth = true,
    )

    internal suspend fun newsWebsitePosts(section: String, link: String, generation: String, cursor: String?) = request(
        "/api/v1/member-access/posts",
        mapOf("section" to section, "link_id" to link, "generation" to generation, "limit" to 20, "cursor" to cursor),
        auth = true,
    )

    internal suspend fun newsWebsiteRead(link: String, input: JSONObject) = request(
        "/api/v1/member-access/linked-websites/${BasstokEndpoint.pathSegment(link)}/read",
        method = "POST", body = input, auth = true,
    )

    internal suspend fun newsWebsiteReply(link: String, input: JSONObject) = request(
        "/api/v1/member-access/linked-websites/${BasstokEndpoint.pathSegment(link)}/xenforo/thread-reply",
        method = "POST", body = input, auth = true,
    )

    internal suspend fun newsCallingEligibility() = request("/api/v1/account/calling/identity", auth = true)

    suspend fun contents(labelId: String? = null, offset: Long = 0) = page(
        request("/api/v1/contents", pageQuery(offset, 30) + mapOf("label_id" to labelId, "order" to "newest"), auth = session != null),
        ::contentSummary,
    )
    suspend fun content(id: String) = content(request("/api/v1/contents/${BasstokEndpoint.pathSegment(id)}", auth = session != null))
    suspend fun contentCapabilities(id: String) = contentCapabilities(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(id)}/capabilities",
            auth = session != null,
        ),
    )
    suspend fun replaceContentModeration(id: String, label: SystemLabel?) = content(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(id)}/moderation",
            method = "PUT",
            body = JSONObject().put("label", label?.wire ?: JSONObject.NULL),
            auth = true,
        ),
    )
    suspend fun replaceContentAudience(id: String, label: SystemLabel?) = content(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(id)}/audience",
            method = "PUT",
            body = JSONObject().put("label", label?.wire ?: JSONObject.NULL),
            auth = true,
        ),
    )
    suspend fun setContentRepliesPaused(id: String, paused: Boolean) = content(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(id)}/replies",
            method = "PUT", body = JSONObject().put("paused", paused), auth = true,
        ),
    )
    suspend fun setContentFeatured(id: String, featured: Boolean) = content(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(id)}/featured",
            method = "PUT", body = JSONObject().put("featured", featured), auth = true,
        ),
    )
    suspend fun asset(id: String) = asset(request("/api/v1/assets/${BasstokEndpoint.pathSegment(id)}", mapOf("metadata" to 1), auth = session != null))
    internal suspend fun savedContactEmailPhotos(owner: MemberIdentity, addresses: List<String>): SavedContactEmailPhotos {
        require(addresses.size in 1..20 && addresses.distinct().size == addresses.size &&
            addresses.all { canonicalEmailPhotoAddress(it) == it })
        val json = request("/api/v1/member-access/saved-contacts/email-photos", method = "POST",
            body = JSONObject().put("addresses", JSONArray(addresses)), auth = true,
            maximumBodyBytes = 8192, maximumResponseBytes = 16 * 1024)
        return com.basstok.app.model.savedContactEmailPhotos(json, owner, addresses)
    }

    internal suspend fun exactPhoneContactPage(owner: MemberIdentity, number: String, cursor: String?): PhoneContactPage {
        require(validPhoneNumber(number))
        require(cursor == null || cursor.toByteArray().size in 1..4096)
        val parameters = buildMap<String, Any> {
            put("view", "recipients"); put("query", number); put("hidden", false)
            put("sort", "recent"); put("list", "all"); put("limit", PhoneContactSelectionLimit)
            cursor?.let { put("cursor", it) }
        }
        val raw = request("/api/v1/member-access/contact-directory", parameters,
            auth = true, maximumResponseBytes = 128 * 1024)
        return phoneContactPage(raw, owner, number)
    }

    internal suspend fun exactPhoneContactPoint(label: PhoneContactLabel): PhoneContactPoint? {
        val id = requireNotNull(label.savedContactId)
        require(Regex("[0-9a-f]{32}").matches(id))
        val raw = request("/api/v1/member-access/saved-contacts/${BasstokEndpoint.pathSegment(id)}",
            auth = true, maximumResponseBytes = 128 * 1024)
        return phoneContactPoint(raw, label)
    }

    internal suspend fun savedContactEmailPhoto(photo: SavedContactEmailPhoto): ByteArray? =
        savedPrivateContactPhoto(photo.contactId, photo.assetId)

    internal suspend fun savedPrivateContactPhoto(contactId: String, assetId: String): ByteArray? {
        require(Regex("[0-9a-f]{32}").matches(contactId) && UUID.fromString(assetId).toString() == assetId)
        val path = "/api/v1/assets/${BasstokEndpoint.pathSegment(assetId)}"
        val raw = request(path, mapOf("metadata" to 1), auth = true, maximumResponseBytes = 8192)
        val metadata = asset(raw)
        val purpose = raw.getJSONObject("member_image")
        require(metadata.id == assetId && purpose.strictString("type") == "private_contact" &&
            purpose.strictString("contact_id") == contactId)
        if (!metadata.mediaType.startsWith("image/") || metadata.size !in 1L..(4L * 1024 * 1024)) return null
        val bytes = requestPayload(path, emptyMap(), "GET", null, true, true, null,
            maximumResponseBytes = 4 * 1024 * 1024)
        require(bytes.size.toLong() == metadata.size &&
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) } == metadata.sha256)
        return bytes
    }

    suspend fun memberAvatar(id: String): ByteArray? {
        val reference = readMember(id).avatar ?: return null
        val metadata = asset(reference.id)
        if (!metadata.mediaType.startsWith("image/") || metadata.size > 4 * 1024 * 1024) return null
        return requestPayload(
            "/api/v1/assets/${BasstokEndpoint.pathSegment(reference.id)}",
            emptyMap(), "GET", null, hasMatchingSession(), true, null,
        )
    }
    fun assetPlayback(id: String): AssetPlayback {
        val credential = session
        return AssetPlayback(
            BasstokEndpoint.url(baseUrl, "/api/v1/assets/${BasstokEndpoint.pathSegment(id)}", emptyMap()),
            buildMap {
                put("x-basstok-platform", "android")
                credential?.let { put("Authorization", "Bearer ${it.token}") }
            },
            credential,
        )
    }
    suspend fun comments(contentId: String, offset: Long = 0) = page(
        request("/api/v1/contents/${BasstokEndpoint.pathSegment(contentId)}/comments", pageQuery(offset, 50) + mapOf("order" to "newest"), auth = session != null),
        ::comment,
    )
    suspend fun comment(contentId: String, id: String) = comment(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(contentId)}/comments/${BasstokEndpoint.pathSegment(id)}",
            auth = session != null,
        ),
    )
    suspend fun replaceCommentModeration(
        contentId: String,
        id: String,
        label: SystemLabel?,
    ) = comment(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(contentId)}/comments/${BasstokEndpoint.pathSegment(id)}/moderation",
            method = "PUT",
            body = JSONObject().put("label", label?.wire ?: JSONObject.NULL),
            auth = true,
        ),
    )
    suspend fun putComment(contentId: String, id: String, body: String, parentId: String? = null, assetIds: List<String> = emptyList()) = comment(
        request(
            "/api/v1/contents/${BasstokEndpoint.pathSegment(contentId)}/comments/${BasstokEndpoint.pathSegment(id)}", method = "PUT",
            body = JSONObject().put("body", body).put("parent_id", parentId).put("asset_ids", JSONArray(assetIds)), auth = true,
        ),
    )
    suspend fun beginContent(
        id: String,
        title: String,
        body: String,
        labelIds: List<String>,
        assetIds: List<String> = emptyList(),
        audience: SystemLabel? = null,
    ) = content(
        request(
            "/api/v1/content-drafts/${BasstokEndpoint.pathSegment(id)}", method = "PUT",
            body = JSONObject()
                .put("title", title)
                .put("body", body)
                .put("labels", JSONArray(labelIds))
                .put("asset_ids", JSONArray(assetIds))
                .apply { if (audience != null) put("audience", audience.wire) },
            auth = true,
        ),
    )
    suspend fun finalizeContent(id: String) = content(request("/api/v1/content-drafts/${BasstokEndpoint.pathSegment(id)}/publish", method = "POST", auth = true))
    suspend fun search(text: String, offset: Long = 0) = page(
        request("/api/v1/search", pageQuery(offset, 30) + mapOf("q" to text), auth = session != null), ::searchHit,
    )
    suspend fun chats(offset: Long = 0) =
        page(request("/api/v1/chats", pageQuery(offset, 50), auth = true), ::chat)

    suspend fun chat(id: String, ownerAccountId: String? = null) = qualifiedChat(
        request("/api/v1/chats/${BasstokEndpoint.pathSegment(id)}",
            query = mapOf("owner_account_id" to ownerAccountId), auth = true), ownerAccountId,
    ).also { require(it.id == id) }

    suspend fun messages(chatId: String, offset: Long = 0, ownerAccountId: String? = null) = page(
        request("/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/messages",
            pageQuery(offset, 50) + mapOf("order" to "newest", "owner_account_id" to ownerAccountId), auth = true),
        ::wireMessage,
    )
    suspend fun message(chatId: String, id: String, ownerAccountId: String? = null) = wireMessage(
        request("/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/messages/${BasstokEndpoint.pathSegment(id)}",
            query = mapOf("owner_account_id" to ownerAccountId), auth = true),
    ).also { require(it.id == id) }

    suspend fun sendMessage(chatId: String, id: String, body: String, assetIds: List<String> = emptyList()) = message(
        request(
            "/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/messages",
            method = "POST", body = JSONObject().put("body", body).put("asset_ids", JSONArray(assetIds)),
            auth = true, idempotencyKey = id,
        ),
    )
    suspend fun signalChatTyping(chatId: String, ownerAccountId: String? = null) {
        request(
            "/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/typing",
            query = mapOf("owner_account_id" to ownerAccountId), method = "POST", auth = true, expectBody = false,
        )
    }


    suspend fun chatPhone(chatId: String, action: ChatPhoneAction = ChatPhoneAction.Load): ChatPhone {
        val path = "/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/phone"
        return com.basstok.app.model.chatPhone(when (action) {
            ChatPhoneAction.Load -> request(path, auth = true)
            is ChatPhoneAction.Connect -> request(path, method = "PUT", auth = true,
                body = JSONObject().put("number", action.number).put("api_key", action.apiKey).put("public_key", action.publicKey))
            ChatPhoneAction.Remove -> request(path, method = "DELETE", auth = true)
            is ChatPhoneAction.Configure -> request("$path/setup", method = "POST", auth = true,
                body = JSONObject().put("connection_id", action.connectionId))
        })
    }


    suspend fun chatCalling(chatId: String, action: ChatCallingAction = ChatCallingAction.Load): ChatCalling {
        val path = "/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/calling"
        return com.basstok.app.model.chatCalling(when (action) {
            ChatCallingAction.Load -> request(path, auth = true)
            is ChatCallingAction.Connect -> request(path, method = "PUT", auth = true,
                body = JSONObject().put("registrar", action.input.registrar)
                    .put("username", action.input.username).put("password", action.input.password)
                    .put("port", action.input.port).put("realm", action.input.realm))
            ChatCallingAction.Remove -> request(path, method = "DELETE", auth = true)
            ChatCallingAction.Reconnect -> request("$path/reconnect", method = "POST", auth = true)
            is ChatCallingAction.FaxReceiving -> request("$path/fax-receiving", method = "PUT", auth = true,
                body = JSONObject().put("connection_id", action.connectionId).put("enabled", action.enabled))
        })
    }

    suspend fun phoneCalls(): List<PhoneCall> = requestArray("/api/v1/phone-calls", auth = true).let { values ->
        require(values.length() <= 16)
        List(values.length()) { com.basstok.app.model.phoneCall(values.getJSONObject(it)) }
    }

    suspend fun phoneCall(callId: String): PhoneCall = com.basstok.app.model.phoneCall(
        request("/api/v1/phone-calls/${BasstokEndpoint.pathSegment(callId)}", auth = true))

    suspend fun answerPhoneCall(callId: String, answerId: UUID): PhoneCallAnswer = phoneCallAnswer(
        request("/api/v1/phone-calls/${BasstokEndpoint.pathSegment(callId)}/answer", method = "POST", auth = true,
            body = JSONObject().put("answer_id", answerId.toString())))

    suspend fun leavePhoneCall(callId: String): PhoneCall = com.basstok.app.model.phoneCall(
        request("/api/v1/phone-calls/${BasstokEndpoint.pathSegment(callId)}/leave", method = "POST", auth = true))

    suspend fun sendSipMessage(chatId: String, id: String, recipient: String, text: String): Message {
        require(validSipRecipient(recipient) && validSipText(text))
        require(UUID.fromString(id).toString() == id)
        return message(request("/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/calling/messages",
            method = "POST", auth = true, idempotencyKey = id,
            body = JSONObject().put("recipient", recipient).put("text", text))).also {
                val metadata = requireNotNull(it.sip)
                require(metadata.direction == "outgoing")
            }
    }


    suspend fun sendFax(chatId: String, id: String, input: FaxSendInput): Message = withContext(Dispatchers.Default) {
        require(UUID.fromString(id).toString() == id)
        val payload = requestPayload("/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/calling/faxes",
            emptyMap(), "POST", input.json(), true, true, id,
            maximumBodyBytes = FaxSendInput.maximumBodyBytes, responseTimeoutMillis = 22 * 60 * 1000)
        require(payload.size <= 65_536)
        message(JSONObject(payload.toString(Charsets.UTF_8))).also { sent ->
            val fax = requireNotNull(sent.fax)
            require(fax.direction == "outgoing" && fax.pages == input.pages.size)
            require(fax.to == input.recipient || (input.connectionId != null && validCallingNumber(input.recipient) &&
                fax.to.startsWith("sip:${input.recipient}@")))
        }
    }

    suspend fun sendSms(chatId: String, id: String, recipient: String, body: String): Message = message(
        request("/api/v1/chats/${BasstokEndpoint.pathSegment(chatId)}/sms", method = "POST", auth = true,
            idempotencyKey = id, body = JSONObject().put("recipient", recipient).put("body", body)),
    )
    suspend fun createChat(id: String, participantIds: List<String>, title: String?) = qualifiedChat(
        request(
            "/api/v1/chats", method = "POST",
            body = JSONObject().put("participant_ids", JSONArray(participantIds)).put("title", title),
            auth = true, idempotencyKey = id,
        ),
    )
    suspend fun notifications(offset: Long = 0) = page(request("/api/v1/notifications", pageQuery(offset, 50), auth = true), ::notification)
    internal suspend fun activityNotification(id: String): Notification {
        require(pushIdentity(id))
        return notification(request("/api/v1/notifications/${BasstokEndpoint.pathSegment(id)}", auth = true))
    }
    internal suspend fun notificationPreferences(): Boolean = notificationPreferences(request("/api/v1/member-access/notification-preferences", auth = true))
    internal suspend fun saveNotificationPreferences(enabled: Boolean) {
        request("/api/v1/member-access/notification-preferences", method = "PUT", auth = true, expectBody = false,
            body = JSONObject().put("optional_notifications_enabled", enabled))
    }
    internal suspend fun registerPush(id: String, token: String, purpose: PushPurpose) {
        require(UUID.fromString(id).toString() == id)
        require(token.length in 1..4096 && token.all { it.code in 33..126 })
        request("/api/v1/push-registrations/$id", method = "PUT", auth = true, expectBody = false,
            body = JSONObject().put("platform", "Android").put("purpose", purpose.name).put("token", token))
    }
    internal suspend fun pushRegistrations(): Page<PushRegistrationMetadata> =
        page(request("/api/v1/push-registrations", mapOf("limit" to "16"), auth = true), ::pushRegistrationMetadata)
    internal suspend fun deletePush(id: String) {
        require(UUID.fromString(id).toString() == id)
        request("/api/v1/push-registrations/$id", method = "DELETE", auth = true, expectBody = false)
    }
    suspend fun markNotification(id: String, read: Boolean = true) {
        request("/api/v1/notifications/${BasstokEndpoint.pathSegment(id)}", method = "PUT", body = JSONObject().put("read", read), auth = true)
    }

    suspend fun foregroundEvents(
        contentId: String? = null,
        chatId: String? = null,
        memberId: String? = null,
        cursor: String? = null,
        ownerAccountId: String? = null,
        receive: suspend (ForegroundSignal) -> Unit,
    ) = withContext(Dispatchers.IO + NetworkTrafficTag) {
        require(listOf(contentId, chatId, memberId).count { it != null } == 1)
        require(ownerAccountId == null || chatId != null)
        val opened = open(
            "/api/v1/events",
            mapOf(
                "content_id" to contentId,
                "chat_id" to chatId,
                "owner_account_id" to ownerAccountId,
                "member_id" to memberId,
                "cursor" to cursor,
            ),
            "GET",
            session != null,
        )
        val connection = opened.connection
        connection.readTimeout = 30_000
        connection.setRequestProperty("accept", "text/event-stream")
        val cancellation = CoroutineScope(currentCoroutineContext()).launch(
            start = CoroutineStart.UNDISPATCHED,
        ) {
            try {
                awaitCancellation()
            } finally {
                connection.disconnect()
            }
        }
        try {
            val status = connection.responseCode
            if (status !in 200..299) throw rejected(opened, status)
            BufferedReader(InputStreamReader(connection.inputStream)).use { reader ->
                var eventType = ""
                var eventCursor: String? = null
                var blockSize = 0
                while (true) {
                    currentCoroutineContext().ensureActive()
                    val line = reader.readLine() ?: break
                    blockSize += line.toByteArray().size
                    if (blockSize > 64 * 1024)
                        throw ApiFailure(0, "invalid_event_stream", true, localized("Live updates need to reconnect."))
                    when {
                        line.startsWith("event:") -> eventType = line.substring(6).trim()
                        line.startsWith("id:") -> eventCursor = line.substring(3).trim().ifEmpty { null }
                        line.startsWith("data:") || line.isEmpty() -> {
                            if (eventType.isNotEmpty() || eventCursor != null)
                                receive(ForegroundSignal(eventType, eventCursor))
                            eventType = ""
                            eventCursor = null
                            blockSize = 0
                        }
                    }
                }
            }
        } finally {
            cancellation.cancel()
            connection.disconnect()
        }
    }

    suspend fun uploadContentAsset(
        contentId: String,
        idempotencyKey: String,
        name: String,
        mediaType: String,
        source: () -> InputStream,
    ) = upload(
        "/api/v1/content-drafts/${BasstokEndpoint.pathSegment(contentId)}/assets",
        emptyMap(),
        name,
        mediaType,
        source,
        idempotencyKey = idempotencyKey,
    )
    suspend fun uploadAsset(
        id: String,
        owner: Map<String, String>,
        name: String,
        mediaType: String,
        source: () -> InputStream,
    ) = upload(
        "/api/v1/assets", owner, name, mediaType, source,
        idempotencyKey = id,
    )

    suspend fun uploadMultipartAsset(
        idempotencyKey: String,
        owner: Map<String, String>,
        attachToParent: Boolean,
        name: String,
        mediaType: String,
        source: () -> InputStream,
    ): Asset = withContext(Dispatchers.IO + NetworkTrafficTag) {
        val digest = MessageDigest.getInstance("SHA-256")
        var size = 0L
        source().use { input ->
            val buffer = ByteArray(1024 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                size += count
                require(size <= 64L * 1024 * 1024 * 1024) { localized("This attachment is too large.") }
                digest.update(buffer, 0, count)
            }
        }
        require(size > 0) { localized("The attachment is empty.") }
        val body = JSONObject()
            .put("name", name)
            .put("media_type", mediaType).put("size", size)
            .put("sha256", digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) })
            .put("attach_to_parent", attachToParent)
        owner.forEach { (key, value) -> body.put(key, value) }
        val admission = request(
            "/api/v1/assets/uploads", method = "POST", body = body, auth = true,
            idempotencyKey = idempotencyKey,
        )
        val validated = validateAssetUploadAdmission(admission, size)
        val uploadPath = BasstokEndpoint.pathSegment(validated.uploadId)
        if (!validated.completed) {
            source().use { input ->
                var number = 1
                var remaining = size
                while (remaining > 0) {
                    val expected = minOf(validated.partSize, remaining).toInt()
                    val bytes = ByteArray(expected)
                    var offset = 0
                    while (offset < expected) {
                        val count = input.read(bytes, offset, expected - offset)
                        require(count > 0) { localized("The attachment changed while it was uploading.") }
                        offset += count
                    }
                    if (number !in validated.uploadedParts) {
                        putBytes("/api/v1/assets/uploads/$uploadPath/parts/$number", bytes)
                    }
                    remaining -= expected
                    number++
                }
                require(input.read() < 0) { localized("The attachment changed while it was uploading.") }
            }
        }
        val completed = asset(
            request("/api/v1/assets/uploads/$uploadPath/complete", method = "POST", auth = true),
        )
        require(completed.id == validated.assetId) {
            localized("Basstok returned a different Asset than the admitted upload.")
        }
        completed
    }

    suspend fun uploadCallRecording(
        call: BasstokCall,
        file: File,
        assetId: String,
    ): Asset = withContext(Dispatchers.IO + NetworkTrafficTag) {
        require(file.isFile && file.length() > 0)
        val video = call.media == CallMedia.Video
        val asset = Asset(
            id = assetId,
            name = "call-${call.id}.${if (video) "mp4" else "m4a"}",
            mediaType = if (video) "video/mp4" else "audio/mp4",
            size = file.length(),
            sha256 = sha256(file),
        )
        val path = "${call.apiPath}/recordings/${BasstokEndpoint.pathSegment(assetId)}"
        val admitted = request(path, query = call.apiQuery, method = "POST", body = asset.json(), auth = true)
        if (admitted.has("id")) return@withContext asset(admitted).also { require(it == asset) }
        val upload = admitted
        val grant = CallRecordingUpload(
            assetId = upload.getString("asset_id"),
            method = when (upload.getString("method")) {
                "dynamic" -> CallRecordingUploadMethod.Dynamic
                "presigned" -> CallRecordingUploadMethod.Presigned
                else -> error(localized("Object Storage returned an invalid recording upload."))
            },
            initiationUrl = upload.optionalString("initiation_url"),
            partUrls = upload.optionalArray("part_urls")?.let { values ->
                List(values.length()) { values.getString(it) }
            },
            completionUrl = upload.optionalString("completion_url"),
            abortUrl = upload.optionalString("abort_url"),
            expiresAt = upload.getString("expires_at"),
            partSize = upload.requiredInt("part_size", minimum = 1),
        )
        require(grant.assetId == assetId && grant.partSize > 0)
        uploadDirectMultipart(file, grant)
        asset(request("$path/complete", query = call.apiQuery, method = "POST", body = asset.json(), auth = true))
            .also { require(it == asset) }
    }

    private fun pageQuery(offset: Long, limit: Int) = mapOf("offset" to offset, "limit" to limit)
    private fun open(
        path: String,
        query: Map<String, Any?>,
        method: String,
        auth: Boolean,
        idempotencyKey: String? = null,
    ): OpenedConnection {
        val connection = URI(BasstokEndpoint.url(baseUrl, path, query)).toURL().openConnection() as HttpURLConnection
        connection.instanceFollowRedirects = false
        if (path == "/api/v1/account/statistics" || path == XmppAccountPath || path.startsWith("$XmppAccountPath/") ||
            path.startsWith("/api/v1/private-chat-histories/") || path == "/api/v1/authored-contributions" ||
            path.startsWith("/api/v1/authored-contributions/") ||
            path.startsWith("/api/v1/calls/") && path.endsWith("/ice-servers")) {
            connection.useCaches = false
            connection.setRequestProperty("Cache-Control", "no-store")
        }
        connection.requestMethod = method
        connection.connectTimeout = connectTimeoutMillis
        connection.readTimeout = readTimeoutMillis
        // Leave Accept-Encoding to the
        // platform: HttpURLConnection negotiates gzip and exposes decoded bytes.
        // An explicit header disables that automatic decompression.
        connection.setRequestProperty("accept", "application/json")
        connection.setRequestProperty("accept-language", AppLocalization.language)
        connection.setRequestProperty("user-agent", "Basstok Android/1")
        // The existing nonidentifying native
        // platform marker classifies this exact Basstok request, not a person.
        connection.setRequestProperty("x-basstok-platform", "android")
        if (idempotencyKey != null) {
            connection.setRequestProperty("idempotency-key", idempotencyKey)
        }
        val credential = if (auth) {
            val credential = session ?: throw ApiFailure(401, "authentication_required", false, localized("Sign in to continue."))
            connection.setRequestProperty("authorization", "Bearer ${credential.token}")
            credential
        } else {
            null
        }
        return OpenedConnection(connection, credential)
    }
    internal suspend fun request(
        path: String,
        query: Map<String, Any?> = emptyMap(),
        method: String = "GET",
        body: JSONObject? = null,
        auth: Boolean = false,
        expectBody: Boolean = true,
        idempotencyKey: String? = null,
        expectedStatus: Int? = null,
        maximumBodyBytes: Int = 1_048_576,
        maximumResponseBytes: Int = 4 * 1024 * 1024,
        passkeySigner: String? = null,
        responseTimeoutMillis: Int = readTimeoutMillis,
    ): JSONObject {
        val payload = requestPayload(
            path, query, method, body, auth, expectBody, idempotencyKey, expectedStatus, maximumBodyBytes,
            responseTimeoutMillis = responseTimeoutMillis, maximumResponseBytes = maximumResponseBytes,
            passkeySigner = passkeySigner,
        )
        return if (payload.isEmpty()) JSONObject() else JSONObject(payload.toString(Charsets.UTF_8))
    }

    internal suspend fun requestArray(
        path: String,
        query: Map<String, Any?> = emptyMap(),
        method: String = "GET",
        body: JSONObject? = null,
        auth: Boolean = false,
        idempotencyKey: String? = null,
    ): JSONArray = JSONArray(
        requestPayload(
            path, query, method, body, auth, true, idempotencyKey,
        ).toString(Charsets.UTF_8),
    )

    internal suspend fun copyCustodyAttachment(
        path: String, query: Map<String, Any?>, attachment: Asset, output: () -> OutputStream,
    ) = withContext(Dispatchers.IO + NetworkTrafficTag) {
        val opened = open(path, query, "GET", true, null)
        val connection = opened.connection
        val cancellation = CoroutineScope(currentCoroutineContext()).launch(start = CoroutineStart.UNDISPATCHED) {
            try { awaitCancellation() } finally { connection.disconnect() }
        }
        try {
            val status = connection.responseCode
            if (status != 200) throw rejected(opened, status)
            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(64 * 1024)
            var size = 0L
            connection.inputStream.use { input ->
                output().use { target ->
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        val count = input.read(buffer)
                        if (count < 0) break
                        size += count
                        require(size <= attachment.size)
                        digest.update(buffer, 0, count)
                        target.write(buffer, 0, count)
                    }
                }
            }
            require(size == attachment.size && digest.digest().joinToString("") { "%02x".format(it) } == attachment.sha256)
        } finally {
            cancellation.cancel()
            connection.disconnect()
        }
    }

    private suspend fun requestPayload(
        path: String,
        query: Map<String, Any?>,
        method: String,
        body: JSONObject?,
        auth: Boolean,
        expectBody: Boolean,
        idempotencyKey: String?,
        expectedStatus: Int? = null,
        maximumBodyBytes: Int = 1_048_576,
        responseTimeoutMillis: Int = readTimeoutMillis,
        maximumResponseBytes: Int = 4 * 1024 * 1024,
        passkeySigner: String? = null,
    ): ByteArray = withContext(Dispatchers.IO + NetworkTrafficTag) {
        val opened = open(path, query, method, auth, idempotencyKey)
        val connection = opened.connection
        if (passkeySigner != null) connection.setRequestProperty("x-basstok-android-signing-sha256", passkeySigner)
        connection.readTimeout = responseTimeoutMillis
        val cancellation = CoroutineScope(currentCoroutineContext()).launch(
            start = CoroutineStart.UNDISPATCHED,
        ) {
            try {
                awaitCancellation()
            } finally {
                connection.disconnect()
            }
        }
        try {
            if (body != null) {
                val encoded = body.toString().toByteArray()
                require(encoded.size <= maximumBodyBytes)
                connection.setRequestProperty("content-type", "application/json")
                connection.doOutput = true
                connection.setFixedLengthStreamingMode(encoded.size)
                connection.outputStream.use { it.write(encoded) }
            }
            val status = connection.responseCode
            if (status !in 200..299) throw rejected(opened, status)
            check(expectedStatus == null || status == expectedStatus) { localized("Basstok returned an unexpected authentication response. Try again.") }
            if (!expectBody || status == 204) ByteArray(0)
            else read(connection.inputStream, maximumResponseBytes)
        } catch (failure: Exception) {
            currentCoroutineContext().ensureActive()
            throw failure
        } finally {
            cancellation.cancel()
            connection.disconnect()
        }
    }

    private fun uploadDirectMultipart(file: File, grant: CallRecordingUpload) {
        when (grant.method) {
            CallRecordingUploadMethod.Dynamic -> uploadDynamicMultipart(file, grant)
            CallRecordingUploadMethod.Presigned -> uploadPresignedMultipart(file, grant)
        }
    }

    private fun uploadDynamicMultipart(file: File, grant: CallRecordingUpload) {
        require(grant.partUrls == null && grant.completionUrl == null && grant.abortUrl == null)
        val initiationUrl = requireNotNull(grant.initiationUrl)
        val admission = directConnection(initiationUrl, "PUT")
        val multipartUrl: String
        try {
            admission.setRequestProperty("opc-multipart", "true")
            val status = admission.responseCode
            if (status !in 200..299) throw failure(admission, status)
            val accessUri = JSONObject(
                read(admission.inputStream, 64 * 1024).toString(Charsets.UTF_8),
            ).getString("accessUri")
            val objectUri = URI(initiationUrl)
            require(objectUri.scheme == "https" && accessUri.startsWith("/p/")) {
                localized("Object Storage returned an invalid recording upload.")
            }
            multipartUrl = URI(
                objectUri.scheme, objectUri.authority, accessUri, null, null,
            ).toString()
        } finally {
            admission.disconnect()
        }

        try {
            val partSize = grant.partSize.toLong()
            val partCount = (file.length() + partSize - 1) / partSize
            require(partCount in 1..4096)
            FileInputStream(file).use { input ->
                for (part in 1..partCount) {
                    val expected = minOf(partSize, file.length() - (part - 1) * partSize).toInt()
                    val connection = directConnection(
                        "${multipartUrl.trimEnd('/')}/$part", "PUT",
                    )
                    try {
                        connection.setRequestProperty("content-type", "application/octet-stream")
                        connection.doOutput = true
                        connection.setFixedLengthStreamingMode(expected)
                        connection.outputStream.use { output ->
                            val buffer = ByteArray(minOf(256 * 1024, expected))
                            var remaining = expected
                            while (remaining > 0) {
                                val count = input.read(buffer, 0, minOf(buffer.size, remaining))
                                require(count > 0) { localized("The recording changed while uploading.") }
                                output.write(buffer, 0, count)
                                remaining -= count
                            }
                        }
                        val status = connection.responseCode
                        if (status !in 200..299) throw failure(connection, status)
                        read(connection.inputStream, 64 * 1024)
                    } finally { connection.disconnect() }
                }
                require(input.read() < 0) { localized("The recording changed while uploading.") }
            }
            val commit = directConnection(multipartUrl, "POST")
            try {
                val status = commit.responseCode
                if (status !in 200..299) throw failure(commit, status)
                read(commit.inputStream, 64 * 1024)
            } finally { commit.disconnect() }
        } catch (error: Throwable) {
            runCatching {
                directConnection(multipartUrl, "DELETE").also { abort ->
                    try { abort.responseCode } finally { abort.disconnect() }
                }
            }
            throw error
        }
    }

    private fun uploadPresignedMultipart(file: File, grant: CallRecordingUpload) {
        require(grant.partSize > 0) {
            localized("Object Storage returned an invalid recording upload.")
        }
        val partSize = grant.partSize.toLong()
        val partCount = (file.length() + partSize - 1) / partSize
        val partUrls = requireNotNull(grant.partUrls)
        val completionUrl = requireNotNull(grant.completionUrl)
        val abortUrl = requireNotNull(grant.abortUrl)
        require(grant.initiationUrl == null && partCount in 1..4096 && partUrls.size == partCount.toInt())
        try {
            val etags = ArrayList<String>(partUrls.size)
            FileInputStream(file).use { input ->
                for ((index, url) in partUrls.withIndex()) {
                    val expected = minOf(partSize, file.length() - index * partSize).toInt()
                    val connection = directConnection(url, "PUT")
                    try {
                        connection.setRequestProperty("content-type", "application/octet-stream")
                        connection.doOutput = true
                        connection.setFixedLengthStreamingMode(expected)
                        connection.outputStream.use { output ->
                            val buffer = ByteArray(minOf(256 * 1024, expected))
                            var remaining = expected
                            while (remaining > 0) {
                                val count = input.read(buffer, 0, minOf(buffer.size, remaining))
                                require(count > 0) { localized("The recording changed while uploading.") }
                                output.write(buffer, 0, count)
                                remaining -= count
                            }
                        }
                        val status = connection.responseCode
                        if (status !in 200..299) throw failure(connection, status)
                        val etag = connection.getHeaderField("ETag")
                        require(!etag.isNullOrEmpty() && etag.length <= 1024 &&
                            '\r' !in etag && '\n' !in etag) {
                            localized("Object Storage returned an invalid recording upload.")
                        }
                        etags += etag
                        read(connection.inputStream, 64 * 1024)
                    } finally { connection.disconnect() }
                }
                require(input.read() < 0) { localized("The recording changed while uploading.") }
            }
            val body = buildString {
                append("<CompleteMultipartUpload>")
                etags.forEachIndexed { index, etag ->
                    append("<Part><PartNumber>").append(index + 1)
                    append("</PartNumber><ETag>").append(xmlEscape(etag))
                    append("</ETag></Part>")
                }
                append("</CompleteMultipartUpload>")
            }.toByteArray(Charsets.UTF_8)
            val complete = directConnection(completionUrl, "POST")
            try {
                complete.setRequestProperty("content-type", "application/xml")
                complete.doOutput = true
                complete.setFixedLengthStreamingMode(body.size)
                complete.outputStream.use { it.write(body) }
                val status = complete.responseCode
                if (status !in 200..299) throw failure(complete, status)
                require(!read(complete.inputStream, 64 * 1024)
                    .toString(Charsets.UTF_8).contains("<Error>"))
            } finally { complete.disconnect() }
        } catch (error: Throwable) {
            runCatching {
                directConnection(abortUrl, "DELETE").also { abort ->
                    try { abort.responseCode } finally { abort.disconnect() }
                }
            }
            throw error
        }
    }

    private fun xmlEscape(value: String): String = value
        .replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        .replace("\"", "&quot;").replace("'", "&apos;")

    private fun directConnection(url: String, method: String): HttpURLConnection =
        URI(url).also { require(it.scheme == "https" && !it.host.isNullOrBlank()) }
            .toURL().openConnection().let { it as HttpURLConnection }.apply {
            requestMethod = method
            connectTimeout = 15_000
            readTimeout = 120_000
            setRequestProperty("user-agent", "Basstok Android/1")
        }

    private fun sha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buffer = ByteArray(1024 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }
    private suspend fun upload(
        path: String,
        owner: Map<String, String>,
        name: String,
        mediaType: String,
        source: () -> InputStream,
        idempotencyKey: String,
    ): Asset = withContext(Dispatchers.IO + NetworkTrafficTag) {
        val opened = open(
            path,
            owner + mapOf("name" to name, "media_type" to mediaType),
            "POST",
            true,
            idempotencyKey = idempotencyKey,
        )
        val connection = opened.connection
        try {
            connection.setRequestProperty("content-type", "application/octet-stream")
            connection.doOutput = true
            connection.setChunkedStreamingMode(16 * 1024)
            source().use { input -> connection.outputStream.use { output ->
                val buffer=ByteArray(16*1024);var total=0
                while(true){val count=input.read(buffer);if(count<0)break;total+=count;require(total<=8*1024*1024){localized("Attachments must be 8 MiB or smaller.")};output.write(buffer,0,count)}
            }}
            val status=connection.responseCode
            if (status !in 200..299) throw rejected(opened, status)
            asset(JSONObject(read(connection.inputStream, 1024*1024).toString(Charsets.UTF_8)))
        } finally { connection.disconnect() }
    }
    private suspend fun putBytes(path: String, bytes: ByteArray) {
        val opened = open(path, emptyMap(), "PUT", true)
        val connection = opened.connection
        try {
            connection.setRequestProperty("content-type", "application/octet-stream")
            connection.doOutput = true
            connection.setFixedLengthStreamingMode(bytes.size)
            connection.outputStream.use { it.write(bytes) }
            val status = connection.responseCode
            if (status !in 200..299) throw rejected(opened, status)
            read(connection.inputStream, 1024 * 1024)
        } finally { connection.disconnect() }
    }
    private fun failure(connection: HttpURLConnection, status: Int): ApiFailure {
        val value = runCatching { JSONObject(read(connection.errorStream, 256 * 1024).toString(Charsets.UTF_8)).getJSONObject("error") }.getOrNull()
        val message = value?.optString("message")?.takeIf(String::isNotBlank) ?: when(status){401->localized("Your session expired. Sign in again.");403->localized("You no longer have access to this.");else->localized("Basstok couldn’t complete that request.")}
        return ApiFailure(
            status, value?.optString("code") ?: "http_$status",
            value?.optBoolean("retryable") ?: (status >= 500), localized(message),
            connection.getHeaderField("Retry-After")?.toLongOrNull()?.takeIf { it in 1L..86_400L },
        )
    }
    private suspend fun rejected(
        opened: OpenedConnection,
        status: Int,
    ): ApiFailure {
        val failure = failure(opened.connection, status)
        if (status == 401) opened.credential?.let { onUnauthorized(it) }
        return failure
    }
    private fun read(input: InputStream?, maximum: Int): ByteArray {
        if (input == null) return ByteArray(0)
        input.use { source -> val output=ByteArrayOutputStream();val buffer=ByteArray(16*1024);var total=0;while(true){val count=source.read(buffer);if(count<0)break;total+=count;if(total>maximum)throw ApiFailure(0,"response_too_large",false,localized("Basstok returned too much data."));output.write(buffer,0,count)};return output.toByteArray() }
    }
}
