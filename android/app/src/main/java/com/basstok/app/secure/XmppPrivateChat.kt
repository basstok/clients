package com.basstok.app.secure

import android.content.Context
import com.basstok.app.PresentationAuthorityFence
import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.MaximumXmppAppPasswords
import com.basstok.app.api.MaximumXmppRoomMembers
import com.basstok.app.api.XmppAccountEndpoint
import com.basstok.app.api.XmppAccepted
import com.basstok.app.api.XmppCredentialStatus
import com.basstok.app.api.XmppInstallationIdentity
import com.basstok.app.api.XmppInstallationProposal
import com.basstok.app.api.XmppRecipient
import com.basstok.app.api.XmppRoom
import com.basstok.app.api.changeXmppRoomMember
import com.basstok.app.api.createXmppAppPassword
import com.basstok.app.api.revokeXmppAppPassword
import com.basstok.app.api.validXmppRoomTitle
import com.basstok.app.api.xmppAccountEndpoint
import com.basstok.app.api.xmppAppPasswords
import com.basstok.app.api.xmppCredentialStatuses
import com.basstok.app.api.xmppRecipient
import com.basstok.app.api.xmppRooms
import com.basstok.app.model.DirectRecipientInput
import com.basstok.app.model.MemberIdentity
import java.security.SecureRandom
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal class XmppChatSelection(val title: String, val fence: PresentationAuthorityFence, val chat: XmppPrivateChat,
                                 val conversationId: String? = null,
                                 val prepareHistory: (suspend () -> XmppHistoryOutcome?)? = null)

internal class XmppTrustPresentation(
    val localFingerprint: String,
    val peerFingerprint: String?,
    val previousFingerprint: String? = null,
)

internal enum class XmppTrustLevel { FirstUse, Remembered, Verified }

internal class XmppChatLine(val id: String, val at: Instant, val mine: Boolean, val text: String?)

internal data class XmppChatPage(
    val items: List<XmppChatLine>,
    val before: String?,
    val pending: Boolean,
    val trustLevel: XmppTrustLevel,
    val deviceBinding: String,
    val lastArchiveId: String? = null,
    val moreForward: Boolean = false,
    val canCompose: Boolean = true,
    val canCatchUp: Boolean = false,
    val deferredIncoming: Boolean = false,
)

internal sealed interface XmppChatOpening {
    class Ready(val page: XmppChatPage) : XmppChatOpening
    class AwaitDevice(val trust: XmppTrustPresentation) : XmppChatOpening
    class ReviewChangedDevice(val trust: XmppTrustPresentation) : XmppChatOpening
}

internal class XmppDeviceUnavailable : Exception("Secure message device unavailable")
internal class XmppIdentityChanged : Exception("Secure message identity changed")
internal class XmppAccessUnavailable : Exception("Secure message access unavailable")
internal class XmppCredentialSetupUnconfirmed(val hasUnreviewedLogins: Boolean) :
    Exception("Secure message setup unconfirmed")
internal class XmppInstallationChanged(val selection: XmppCredentialStatus) :
    Exception("Another secure messaging installation is active") {
    val fingerprint: String
        get() = checkNotNull(selection.activeInstallation).identityKey.let { key ->
            OmemoPublicKey(xmppBytes(key, OmemoPublicKeySize, OmemoPublicKeySize)).fingerprint()
        }
}
internal enum class XmppSendResult { Accepted, AwaitingReceipt, EarlierSubmissionAwaitingReceipt }

private data class XmppRetirementOwner(val origin: String, val owner: MemberIdentity, val jid: String)

/** The signed-in installation and its scoped XMPP credential. */
internal class XmppInstallation(
    context: Context,
    private val api: BasstokApi,
    private val owner: MemberIdentity,
    val endpoint: XmppAccountEndpoint,
    private val connectStream: (XmppAccountEndpoint, CharArray) -> XmppStream,
    private val retirementScope: CoroutineScope,
    private val checkRetirementAuthority: suspend () -> Unit,
    private val revokeDisplacedLogin: suspend BasstokApi.(String) -> Unit,
    private val makeHistoryProvider: (Context, String, XmppHistoryOwner) -> XmppHistoryKeyProvider,
) {
    suspend fun publish() = operate(createIfAbsent = true) { _, _, _ -> Unit }

    private val context = context.applicationContext
    private val activeStream = java.util.concurrent.atomic.AtomicReference<XmppStream?>()
    @Volatile private var closed = false
    val historyOwner get() = XmppHistoryOwner(owner, endpoint.jid)
    val restoredHistory by lazy { XmppHistoryStore(context, api.baseUrl, historyOwner) }
    val historyBlockStore by lazy { makeHistoryProvider(context, api.baseUrl, historyOwner) }

    fun close() {
        closed = true
        runCatching { activeStream.getAndSet(null)?.close() }
    }

    suspend fun requireCurrent() {
        currentCoroutineContext().ensureActive()
        if (closed) throw CancellationException()
    }


    suspend fun createRoom(title: String, members: List<MemberIdentity>, authorize: suspend () -> Unit): XmppRoom {
        require(endpoint.encryptedRooms && validXmppRoomTitle(title) &&
            title.none { it == '\ufffe' || it == '\uffff' } && title.encodeToByteArray().decodeToString() == title &&
            members.size in 2 until MaximumXmppRoomMembers && members.toSet().size == members.size &&
            members.none { it.accountId == owner.accountId })
        val ordered = members.sortedWith(compareBy(MemberIdentity::accountId, MemberIdentity::memberId))
        val intent = omemoScopeKey(title, *ordered.flatMap { listOf(it.accountId, it.memberId) }.toTypedArray())
        val (store, address, attempt) = operate { store, wire, _ ->
            authorize()
            // Persist before the first room stanza so a fresh stream can resume.
            val selected = store.prepareRoomCreation(intent)
            val address = wire.createRoom(endpoint.host, selected.requestId, title, authorize)
            Triple(store, address, selected)
        }
        var cursor: String? = null
        do {
            authorize()
            val page = api.xmppRooms(owner, endpoint, cursor)
            val matches = page.items.filter { it.jid == address }
            if (matches.isNotEmpty()) {
                var room = matches.singleOrNull()?.takeIf { it.joined && it.title == title && it.founder == owner }
                    ?: throw XmppAccessUnavailable()
                for (member in members) {
                    authorize()
                    if (room.members.none { it.member == member } && room.pending.none { it.member == member })
                        room = api.changeXmppRoomMember(owner, endpoint, room, member, remove = false)
                }
                authorize()
                withContext(Dispatchers.IO) { store.finishRoomCreation(attempt) }
                return room
            }
            cursor = page.cursor
        } while (cursor != null)
        throw XmppAccessUnavailable()
    }

    suspend fun <T> operate(
        retryCredentialSetup: Boolean = false,
        createIfAbsent: Boolean = false,
        replace: XmppCredentialStatus? = null,
        unavailableHistory: (suspend (OmemoDeviceStore, XmppWire) -> T)? = null,
        action: suspend (OmemoDeviceStore, XmppWire, OmemoLocalDevice) -> T,
    ): T = withContext(Dispatchers.IO) {
        lock.withLock {
            requireCurrent()
            val local = checkNotNull(localDevice(create = true))
            val store = OmemoDeviceStore(context, local)
            val bundle = store.bundle(create = true)
            // An open compose surface can outlive a capability rollout or withdrawal.
            if (api.xmppAccountEndpoint() != endpoint) throw XmppAccessUnavailable()
            val credential = if (endpoint.boundDeviceCredentials) {
                try { boundCredential(store, bundle, retryCredentialSetup, replace) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (failure: Exception) {
                    if (unavailableHistory == null || replace != null ||
                        failure !is XmppDeviceUnavailable && failure !is XmppIdentityChanged &&
                        failure !is XmppCredentialSetupUnconfirmed)
                        throw failure
                    val history = store.login() ?: throw failure
                    return@withLock withWire(history) { unavailableHistory(store, it) }
                }
            } else {
                check(replace == null)
                if (store.hasBoundSetup()) throw XmppAccessUnavailable()
                credential(store, retryCredentialSetup)
            }
            if (endpoint.boundDeviceCredentials) {
                try { store.boundRetirement()?.let { scheduleBoundRetirement(store, it) } }
                catch (_: Exception) { /* The selected credential can proceed while cleanup is unavailable. */ }
            }
            withWire(credential) { wire ->
                if (createIfAbsent) ensurePublished(wire, store.bundle())
                requireCurrent()
                action(store, wire, local)
            }
        }
    }

    suspend fun <T> withHistoryDevice(action: suspend (OmemoDeviceStore, XmppLocalLogin) -> T): T =
        withContext(Dispatchers.IO) {
            lock.withLock {
                requireCurrent()
                checkRetirementAuthority()
                if (!endpoint.readableHistoryRecovery || api.xmppAccountEndpoint() != endpoint) throw XmppAccessUnavailable()
                val local = localDevice(create = false) ?: throw XmppDeviceUnavailable()
                val store = OmemoDeviceStore(context, local)
                val login = store.activeBoundLogin() ?: throw XmppDeviceUnavailable()
                try {
                    val active = api.xmppCredentialStatuses().singleOrNull {
                        it.id == login.id && it.activeInstallation == store.bundle().installationIdentity()
                    }
                    if (active == null) throw XmppDeviceUnavailable()
                    checkRetirementAuthority()
                    action(store, login)
                } finally {
                    login.password.fill('\u0000')
                }
            }
        }

    suspend fun requireHistoryAuthority() {
        requireCurrent()
        checkRetirementAuthority()
    }

    private fun localDevice(create: Boolean): OmemoLocalDevice? {
        val install = installStorage(context, api.baseUrl, owner)
        val id = synchronized(omemoStoreLock) {
            if (!create && !install.exists()) return null
            install.transact(create) { rows ->
                val key = "id/${endpoint.jid}"
                val existing = rows.read(key)
                if (existing != null) {
                    check(existing.size == 4)
                    java.nio.ByteBuffer.wrap(existing).int.also { check(it > 0) }
                } else if (create) {
                    val allocated = random.nextInt(Int.MAX_VALUE - 1) + 1
                    rows.write(key, java.nio.ByteBuffer.allocate(4).putInt(allocated).array())
                    allocated
                } else null
            }
        }
        return id?.let { OmemoLocalDevice(api.baseUrl, owner, endpoint.jid, it) }
    }

    private suspend fun <T> withWire(login: XmppLocalLogin, action: suspend (XmppWire) -> T): T {
        try {
            requireCurrent()
            return connectStream(endpoint, login.password).use { stream ->
                activeStream.set(stream)
                try {
                    requireCurrent()
                    action(XmppWire(stream, endpoint.jid))
                } finally { activeStream.compareAndSet(stream, null) }
            }
        } finally { login.password.fill('\u0000') }
    }

    private suspend fun boundCredential(store: OmemoDeviceStore, local: OmemoBundle, retry: Boolean,
                                        replace: XmppCredentialStatus?): XmppLocalLogin {
        val identity = local.installationIdentity()
        var statuses = api.xmppCredentialStatuses()
        val initialActive = statuses.singleOrNull { it.activeInstallation != null }
        if (replace != null && initialActive != replace) throw XmppDeviceUnavailable()
        val saved = store.activeBoundLogin()
        if (saved != null) {
            try {
                if (initialActive != null && initialActive.id == saved.id && initialActive.activeInstallation == identity) {
                    retireLegacyLogin(store, statuses.map { it.id }.toSet())
                    return saved
                }
                if (statuses.any { it.id == saved.id }) throw XmppDeviceUnavailable()
            } catch (failure: Exception) {
                saved.password.fill('\u0000')
                throw failure
            }
            saved.password.fill('\u0000')
        }

        var earlier = store.boundSetup()
        val pending = store.pendingBoundLogin()
        if (pending != null) {
            val setup = checkNotNull(earlier)
            val selectedPending = initialActive != null && initialActive.id == pending.id &&
                initialActive.activeInstallation == identity
            if (selectedPending || setup.allows(initialActive)) {
                return finishBoundSetup(store, local, setup, pending, statuses)
            }
            abandonBoundProposal(store, setup, pending, statuses)
            statuses = api.xmppCredentialStatuses()
            earlier = null
        }
        val active = statuses.singleOrNull { it.activeInstallation != null }
        if (replace != null && active != replace) throw XmppDeviceUnavailable()
        val interrupted = earlier
        if (interrupted != null && !interrupted.allows(active)) {
            val unreviewed = statuses.any { it.id !in interrupted.before && it.activeInstallation == null }
            if (unreviewed) throw XmppCredentialSetupUnconfirmed(true)
            store.clearUnissuedBoundSetup(interrupted)
            earlier = null
        }
        if (active != null && earlier == null) {
            val previous = checkNotNull(active.activeInstallation)
            if (!store.canReplaceFromFreshDevice() || previous.device == identity.device ||
                previous.identityKey == identity.identityKey) throw XmppDeviceUnavailable()
            if (replace != active) throw XmppInstallationChanged(active)
        }
        val before = statuses.map { it.id }.toSet()
        if (earlier != null) {
            check(earlier.proposal.device == identity)
            val unreviewed = before.any { it !in earlier.before }
            if (unreviewed || !retry) throw XmppCredentialSetupUnconfirmed(unreviewed)
        }
        // Preserve the existing review rule if a pre-binding password request was interrupted.
        store.loginAttempt()?.let { attempted ->
            val unreviewed = before.any { it !in attempted }
            if (unreviewed || !retry) throw XmppCredentialSetupUnconfirmed(unreviewed)
        }
        val setup = when {
            earlier != null -> earlier.copy(before = before, previousBoundId = active?.id)
            active != null -> XmppBoundSetup(
                XmppInstallationProposal(identity, checkNotNull(active.activeInstallation)), before, null, active.id,
            )
            else -> newBoundSetup(store, identity, before, saved != null)
        }
        return issueBoundCredential(store, local, setup)
    }

    private suspend fun issueBoundCredential(store: OmemoDeviceStore, local: OmemoBundle,
                                             setup: XmppBoundSetup): XmppLocalLogin {
        if (setup.before.size >= MaximumXmppAppPasswords) throw XmppAccessUnavailable()
        requireCurrent()
        store.recordBoundSetup(setup)
        val issued = try { api.createXmppAppPassword(setup.proposal) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (failure: Exception) {
            val current = api.xmppCredentialStatuses()
            if (current.any { it.id !in setup.before && it.activeInstallation == null })
                throw XmppCredentialSetupUnconfirmed(true)
            if (failure is ApiFailure && failure.status == 409 && failure.code == "xmpp_conflict") {
                store.clearUnissuedBoundSetup(setup)
                throw XmppDeviceUnavailable()
            }
            throw XmppCredentialSetupUnconfirmed(false)
        }
        val login = XmppLocalLogin(issued.id, issued.password.toCharArray())
        try { store.savePendingBoundLogin(setup, login) }
        catch (failure: Exception) {
            login.password.fill('\u0000')
            throw failure
        }
        try {
            return finishBoundSetup(store, local, setup, login, api.xmppCredentialStatuses())
        } finally { login.password.fill('\u0000') }
    }

    private suspend fun newBoundSetup(store: OmemoDeviceStore, identity: XmppInstallationIdentity, ids: Set<String>,
                                      retiredBinding: Boolean): XmppBoundSetup {
        val legacy = store.login()
        val previous = if (legacy == null) {
            identity.takeIf { retiredBinding }
        } else if (legacy.id in ids) {
            withWire(legacy) { wire ->
                val devices = wire.devices(endpoint.jid)
                if (devices.isEmpty()) null
                else {
                    if (devices != listOf(identity.device)) throw XmppDeviceUnavailable()
                    val key = wire.bundle(endpoint.jid, identity.device)?.identity ?: throw XmppDeviceUnavailable()
                    if (xmppBase64(key.bytes()) != identity.identityKey) throw XmppIdentityChanged()
                    identity
                }
            }
        } else {
            legacy.password.fill('\u0000')
            // The server checks whether the sealed identity still matches the prior device.
            identity
        }
        return XmppBoundSetup(XmppInstallationProposal(identity, previous), ids, legacy?.id)
    }

    private fun XmppBoundSetup.allows(selected: XmppCredentialStatus?): Boolean =
        if (previousBoundId == null) selected == null
        // A reissued credential for the same public key represents the same installation. The
        // Engine separately validates the exact credential it captured when it issued the proposal.
        else selected != null && selected.activeInstallation == proposal.previous

    private suspend fun abandonBoundProposal(store: OmemoDeviceStore, setup: XmppBoundSetup,
                                              pending: XmppLocalLogin, statuses: List<XmppCredentialStatus>) {
        pending.password.fill('\u0000')
        requireCurrent()
        val known = statuses.singleOrNull { it.id == pending.id }
        if (known != null) {
            if (known.activeInstallation != null) throw XmppDeviceUnavailable()
            // A different confirmed winner prevents this immutable proposal from activating.
            val winner = statuses.singleOrNull { it.activeInstallation != null } ?: throw XmppDeviceUnavailable()
            if (setup.allows(winner)) throw XmppDeviceUnavailable()
            api.revokeXmppAppPassword(pending.id)
        }
        store.abandonInactiveBoundSetup(setup, pending.id)
    }

    private suspend fun finishBoundSetup(store: OmemoDeviceStore, local: OmemoBundle, setup: XmppBoundSetup,
                                         login: XmppLocalLogin, statuses: List<XmppCredentialStatus>): XmppLocalLogin {
        val id = login.id
        val confirmed = try {
            check(setup.proposal.device == local.installationIdentity())
            val status = statuses.singleOrNull { it.id == id }
            if (status?.activeInstallation == setup.proposal.device) statuses else {
                if (status?.activeInstallation != null || !setup.allows(statuses.singleOrNull { it.activeInstallation != null }))
                    throw XmppDeviceUnavailable()
                if (status == null) {
                    store.clearPendingBoundLogin(setup, id)
                    throw XmppCredentialSetupUnconfirmed(statuses.any { it.id !in setup.before })
                }
                // A successful IQ and a lost IQ receipt use the same independent HTTPS proof.
                val failure = try {
                    withWire(login) { it.publishGuardedDevice(local, setup.proposal.previous) }
                    null
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (problem: Exception) { problem }
                val refreshed = api.xmppCredentialStatuses()
                if (refreshed.none { it.id == id && it.activeInstallation == setup.proposal.device }) {
                    if (refreshed.none { it.id == id }) {
                        store.clearPendingBoundLogin(setup, id)
                        throw XmppCredentialSetupUnconfirmed(refreshed.any { it.id !in setup.before })
                    }
                    if (failure is XmppDeviceUnavailable || !setup.allows(refreshed.singleOrNull { it.activeInstallation != null }))
                        throw XmppDeviceUnavailable()
                    throw XmppCredentialSetupUnconfirmed(false)
                }
                refreshed
            }
        } finally { login.password.fill('\u0000') }
        requireCurrent()
        store.activateBoundLogin(setup, id)
        retireLegacyLogin(store, confirmed.map { it.id }.toSet())
        return checkNotNull(store.activeBoundLogin())
    }

    private suspend fun retireLegacyLogin(store: OmemoDeviceStore, ids: Set<String>) {
        val id = store.retiringLegacyLogin() ?: return
        requireCurrent()
        if (id in ids) {
            try { api.revokeXmppAppPassword(id) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { return }
        }
        store.finishLegacyRetirement(id)
    }

    private fun scheduleBoundRetirement(store: OmemoDeviceStore, pending: XmppBoundRetirement) {
        val scope = XmppRetirementOwner(api.baseUrl, owner, endpoint.jid)
        retirementScope.launch(Dispatchers.IO) {
            if (!synchronized(retiringOwners) { retiringOwners.add(scope) }) return@launch
            try {
                if (store.boundRetirement() != pending) return@launch
                checkRetirementAuthority()
                if (api.xmppAccountEndpoint() != endpoint) return@launch
                val current = api.xmppCredentialStatuses()
                val selected = XmppCredentialStatus(pending.successorId, pending.successor)
                if (current.singleOrNull { it.activeInstallation != null } != selected) return@launch
                if (current.any { it.id == pending.previousId }) {
                    if (store.boundRetirement() != pending) return@launch
                    checkRetirementAuthority()
                    api.revokeDisplacedLogin(pending.previousId)
                    if (api.xmppCredentialStatuses().any { it.id == pending.previousId }) return@launch
                }
                checkRetirementAuthority()
                store.finishBoundRetirement(pending)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Keep the sealed intent through failures and lost responses.
            } finally {
                synchronized(retiringOwners) { retiringOwners.remove(scope) }
            }
        }
    }

    private suspend fun credential(store: OmemoDeviceStore, retry: Boolean): XmppLocalLogin {
        val activeIds = api.xmppAppPasswords()
        store.login()?.let {
            if (it.id in activeIds) return it
            it.password.fill('\u0000')
            throw XmppAccessUnavailable()
        }
        val before = store.loginAttempt()
        if (before != null) {
            val unreviewed = activeIds.any { it !in before }
            if (unreviewed || !retry) throw XmppCredentialSetupUnconfirmed(unreviewed)
        }
        if (activeIds.size >= MaximumXmppAppPasswords) throw XmppAccessUnavailable()
        requireCurrent()
        store.recordLoginAttempt(activeIds)
        try {
            val issued = api.createXmppAppPassword()
            return XmppLocalLogin(issued.id, issued.password.toCharArray()).also {
                try { store.saveLogin(it) } catch (failed: Exception) {
                    it.password.fill('\u0000')
                    runCatching { api.revokeXmppAppPassword(it.id) }
                    throw failed
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            val latest = api.xmppAppPasswords()
            throw XmppCredentialSetupUnconfirmed(latest.any { it !in activeIds })
        }
    }

    fun ensurePublished(wire: XmppWire, local: OmemoBundle) {
        val announced = wire.devices(endpoint.jid)
        val device = local.device.toUInt()
        if (announced.any { it != device }) throw XmppDeviceUnavailable()
        val currentList = if (announced.isEmpty() && endpoint.guardedDeviceEnrollment) {
            if (endpoint.boundDeviceCredentials) throw XmppDeviceUnavailable()
            wire.publishGuardedDevice(local)
            wire.devices(endpoint.jid).also { xmppRequire(it == listOf(device)) }
        } else announced
        val published = if (device in currentList) wire.bundle(endpoint.jid, device) else null
        if (endpoint.guardedDeviceEnrollment && published?.identity != local.identity)
            throw XmppIdentityChanged()
        if (published != null && published.identity != local.identity) throw XmppIdentityChanged()
        if (published == null || published.signed.id != local.signed.id || published.signed.key != local.signed.key ||
            !published.signature.contentEquals(local.signature) ||
            published.prekeys.associate { it.id to it.key } != local.prekeys.associate { it.id to it.key })
            wire.publish(local, currentList)
    }

    fun isPublishedDevice(wire: XmppWire, local: OmemoBundle): Boolean {
        val id = local.device.toUInt()
        return wire.devices(endpoint.jid) == listOf(id) && wire.bundle(endpoint.jid, id)?.identity == local.identity
    }

    companion object {
        private val random = SecureRandom()
        private val lock = Mutex()
        private val retiringOwners = mutableSetOf<XmppRetirementOwner>()

        private fun installStorage(context: Context, origin: String, owner: MemberIdentity): OmemoStorage {
            val scope = omemoScopeKey(*omemoOwnerScope(origin, owner, "installation"))
            return OmemoStorage(java.io.File(context.noBackupFilesDir, "omemo-install-$scope"), "install-$scope")
        }
    }
}

/** Only an explicitly opened, exact counterpart may reach the peer ratchet. */
internal class XmppPrivateChat(
    private val installation: XmppInstallation,
    private val api: BasstokApi,
    private val recipient: XmppRecipient,
    private val input: DirectRecipientInput?,
    private val readAcceptance: suspend BasstokApi.(String, String, XmppEncrypted) -> XmppAccepted?,
    private val peerBundle: (XmppWire, String, UInt) -> XmppRemoteBundle?,
    private val historyChanged: () -> Unit,
) {
    private val endpoint get() = installation.endpoint
    fun close() = installation.close()
    private suspend fun requireCurrent() = installation.requireCurrent()

    suspend fun open(retryCredentialSetup: Boolean = false, after: String? = null,
                     replacement: XmppInstallationChanged? = null): XmppChatOpening =
        operate(retryCredentialSetup, activePeer = input != null, replace = replacement?.selection, unavailableHistory =
            if (input == null) ({ store, wire -> XmppChatOpening.Ready(readOnlyHistory(store, wire)) }) else null
        ) { store, wire, local ->
        val peer = findForRead(store, wire)
        if (peer == null) return@operate if (input == null) {
            XmppChatOpening.Ready(readOnlyHistory(store, wire))
        } else XmppChatOpening.AwaitDevice(XmppTrustPresentation(store.bundle().identity.fingerprint(), null))
        val saved = store.peerTrust(peer)
        if (saved != null && !saved.matches(peer))
            return@operate XmppChatOpening.ReviewChangedDevice(presentTrust(store, peer, saved))
        XmppChatOpening.Ready(refresh(store, wire, local, peer, saved?.level() ?: XmppTrustLevel.FirstUse, after = after))
    }

    suspend fun fingerprint(): XmppTrustPresentation = operate(activePeer = true) { store, wire, _ ->
        val peer = requirePeer(wire).first
        val prior = store.peerTrust(peer)?.takeUnless { it.matches(peer) }
        presentTrust(store, peer, prior)
    }

    suspend fun verify(fingerprint: String): XmppChatPage? = operate(activePeer = true) { store, wire, local ->
        val peer = requirePeer(wire).first
        val expected = fingerprint.filterNot(Char::isWhitespace).lowercase(java.util.Locale.ROOT)
        if (peer.identity.fingerprint().filterNot(Char::isWhitespace) != expected) return@operate null
        requireCurrent()
        val saved = store.peerTrust(peer)
        if (saved != null && !saved.matches(peer)) reconcileEarlierDevice(store, peer, saved, local)
        store.verify(peer, saved)
        refresh(store, wire, local, peer, XmppTrustLevel.Verified)
    }

    suspend fun refresh(before: String? = null): XmppChatPage = operate(
        activePeer = input != null,
        unavailableHistory = if (input == null) ({ store, wire -> readOnlyHistory(store, wire, before) }) else null,
    ) { store, wire, local ->
        val peer = findForRead(store, wire) ?: return@operate readOnlyHistory(store, wire, before)
        val known = store.peerTrust(peer)
        if (known != null && !known.matches(peer)) throw XmppIdentityChanged()
        refresh(store, wire, local, peer, known?.level() ?: XmppTrustLevel.FirstUse, before)
    }

    suspend fun send(text: String?, displayedDevice: String?): XmppSendResult = operate(activePeer = true) { store, wire, local ->
        val (peer, key) = requirePeer(wire)
        val saved = store.peerTrust(peer)
        if (saved != null && !saved.matches(peer)) throw XmppIdentityChanged()
        if (text == null && saved == null) throw XmppIdentityChanged()
        if (text != null && displayedDevice != peer.binding()) throw XmppIdentityChanged()
        val staged = saved?.let { store.stagedSend(peer) }
        if (staged != null && text != null) return@operate XmppSendResult.EarlierSubmissionAwaitingReceipt
        val pending = if (text != null) {
            if (!flushHeartbeat(store, wire, local, peer)) throw XmppProtocolFailure()
            val clear = text.encodeToByteArray()
            try {
                require(clear.size in 1..OmemoMaxBody && text.isNotBlank())
                val origin = UUID.randomUUID().toString()
                val encrypted = store.prepareSend(peer, origin, clear, key.initial(random.nextInt(key.prekeys.size)),
                    retainHistory = true, rememberOnFirstUse = saved == null)
                OmemoPending(origin, encrypted)
            } finally { clear.fill(0) }
        } else staged
        if (pending == null) return@operate XmppSendResult.Accepted
        try {
            val receipt = transmit(wire, local, peer, pending.id, pending.value)
            if (receipt != null) {
                val content = XmppEncrypted.single(local.device, peer.device, pending.value)
                store.confirmSend(peer, pending.id, receipt.id, outgoingHistory(receipt, pending.id, content))
            }
            if (receipt != null) XmppSendResult.Accepted else XmppSendResult.AwaitingReceipt
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // The durable staging row already owns this exact user submission.
            XmppSendResult.AwaitingReceipt
        }
    }

    private suspend fun transmit(wire: XmppWire, local: OmemoLocalDevice, peer: OmemoVerifiedPeer,
                                 origin: String, message: OmemoMessage): XmppAccepted? {
        val expected = XmppEncrypted.single(local.device, peer.device, message)
        return transmitXmppDirect(wire, endpoint.host, recipient.jid, origin, expected, ::requireCurrent) { id, content ->
            api.readAcceptance(recipient.jid, id, content)
        }
    }

    private suspend fun reconcileEarlierDevice(store: OmemoDeviceStore, peer: OmemoVerifiedPeer,
                                               saved: OmemoPeerTrust, local: OmemoLocalDevice) {
        val old = OmemoVerifiedPeer(peer.owner, peer.jid, saved.device, saved.identity)
        retainStagedReceive(store, old)
        store.stagedSend(old)?.let { pending ->
            val content = XmppEncrypted.single(local.device, old.device, pending.value)
            val archive = api.readAcceptance(peer.jid, pending.id, content) ?: throw XmppEarlierDevicePending()
            store.confirmSend(old, pending.id, archive.id, outgoingHistory(archive, pending.id, content))
        }
    }

    private fun retainStagedReceive(store: OmemoDeviceStore, peer: OmemoVerifiedPeer) {
        // This row contains the authenticated state written before interruption.
        store.stagedReceive(peer)?.let {
            it.value.body.fill(0)
            store.confirmReceive(peer, it.id, retainHistory = true)
        }
    }

    private suspend fun flushHeartbeat(store: OmemoDeviceStore, wire: XmppWire, local: OmemoLocalDevice,
                                       peer: OmemoVerifiedPeer): Boolean =
        flushXmppHeartbeat(store, peer) { origin, message -> transmit(wire, local, peer, origin, message) }

    private suspend fun flushReceivedHeartbeat(store: OmemoDeviceStore, wire: XmppWire, local: OmemoLocalDevice,
                                               peer: OmemoVerifiedPeer): Boolean =
        try { flushHeartbeat(store, wire, local, peer) }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { false }

    private suspend fun refresh(store: OmemoDeviceStore, wire: XmppWire, local: OmemoLocalDevice,
                                peer: OmemoVerifiedPeer, level: XmppTrustLevel, before: String? = null,
                                after: String? = null): XmppChatPage {
        var currentLevel = level
        if (currentLevel != XmppTrustLevel.FirstUse) retainStagedReceive(store, peer)
        val page = wire.readArchive(recipient.jid, before, after?.takeIf { endpoint.archiveInbox })
        var canReceive = currentLevel == XmppTrustLevel.FirstUse || flushReceivedHeartbeat(store, wire, local, peer)
        var last = after
        val lines = page.items.mapNotNull { row ->
            if (canReceive) last = row.id
            val mine = row.from == endpoint.jid
            val control = row.content.ciphertext == null
            if (control && (mine || store.sawControl(peer, row.id))) return@mapNotNull null
            val history = if (control) null else archiveHistory(row)
            var clear = if (control) null else store.archivedBody(peer, row.id, row.content, mine, history)
            if (history != null && clear == null) {
                val recovered = installation.restoredHistory.body(history)
                if (recovered != null) return@mapNotNull XmppChatLine(row.id, row.at, mine, recovered)
            }
            if (canReceive && clear == null && !mine && row.content.senderDevice == peer.device.toUInt()) {
                requireCurrent()
                val remember = currentLevel == XmppTrustLevel.FirstUse
                row.content.forDevice(local.device)?.let { body ->
                    val received = store.receive(peer, row.id, body, rememberOnFirstUse = remember, history = history)
                    if (received != null) {
                        clear = received.body
                        try {
                            if (remember) currentLevel = XmppTrustLevel.Remembered
                            else store.confirmReceive(peer, row.id, retainHistory = true, history = history)
                            if (received.heartbeat != null)
                                canReceive = flushReceivedHeartbeat(store, wire, local, peer)
                        } catch (failure: Exception) {
                            received.body.fill(0)
                            throw failure
                        }
                    }
                }
            }
            val body = clear
            try {
                if (control) return@mapNotNull null
                XmppChatLine(row.id, row.at, mine, body?.omemoText())
            } finally { body?.fill(0) }
        }
        requireCurrent()
        if (canReceive) {
            // A committed message remains readable while its prekey update is retried.
            try { installation.ensurePublished(wire, store.bundle()) }
            catch (_: XmppProtocolFailure) { /* Reconcile publication on the next connection. */ }
        }
        return XmppChatPage(lines, page.continuation.takeIf { after == null }, store.stagedSend(peer) != null,
            currentLevel, peer.binding(), last,
            moreForward = after != null && (page.continuation != null || !canReceive), canCatchUp = endpoint.archiveInbox,
            deferredIncoming = !canReceive)
    }

    private fun readOnlyHistory(store: OmemoDeviceStore, wire: XmppWire, before: String? = null): XmppChatPage {
        val page = wire.readArchive(recipient.jid, before)
        val lines = page.items.mapNotNull { row ->
            if (row.content.ciphertext == null) return@mapNotNull null
            val mine = row.from == endpoint.jid
            val history = archiveHistory(row)
            val clear = store.archivedBody(recipient.owner, recipient.jid, row.id, row.content, mine, history)
            try {
                XmppChatLine(row.id, row.at, mine, clear?.omemoText() ?: history?.let(installation.restoredHistory::body))
            } finally { clear?.fill(0) }
        }
        return XmppChatPage(lines, page.continuation, false, XmppTrustLevel.FirstUse, "", canCompose = false)
    }

    private fun archiveHistory(row: XmppArchivedMessage): XmppHistoryCoordinate? =
        if (endpoint.readableHistoryRecovery) knownHistoryCoordinate(
            installation.historyOwner, XmppHistoryOwner(recipient.owner, recipient.jid), row,
        ) else null

    private fun outgoingHistory(receipt: XmppAccepted, origin: String, content: XmppEncrypted): XmppHistoryCoordinate? =
        receipt.recordedAtMillis?.takeIf { endpoint.readableHistoryRecovery }?.let { stamp ->
            knownOutgoingHistoryCoordinate(installation.historyOwner, XmppHistoryOwner(recipient.owner, recipient.jid),
                receipt.id, origin, stamp, content)
        }

    private suspend fun <T> operate(retryCredentialSetup: Boolean = false,
                                    activePeer: Boolean = false,
                                    replace: XmppCredentialStatus? = null,
                                    unavailableHistory: (suspend (OmemoDeviceStore, XmppWire) -> T)? = null,
                                    action: suspend (OmemoDeviceStore, XmppWire, OmemoLocalDevice) -> T): T {
        requireCurrent()
        if (activePeer && input != null) {
            val current = try { api.xmppRecipient(input) } catch (failure: ApiFailure) {
                if (failure.status in listOf(401, 403, 404)) throw XmppAccessUnavailable()
                throw failure
            }
            if (current.jid != recipient.jid || current.owner != recipient.owner) throw XmppIdentityChanged()
        }
        return installation.operate(retryCredentialSetup, createIfAbsent = input != null || activePeer,
            replace = replace, unavailableHistory = unavailableHistory, action = action).also { historyChanged() }
    }

    private fun findForRead(store: OmemoDeviceStore, wire: XmppWire): OmemoVerifiedPeer? {
        return if (input != null) findPeer(wire)?.first else {
            try {
                if (installation.isPublishedDevice(wire, store.bundle())) findPeer(wire)?.first else null
            } catch (_: XmppPepUnavailable) { null }
            catch (_: XmppDeviceUnavailable) { null }
        }
    }

    private fun requirePeer(wire: XmppWire): Pair<OmemoVerifiedPeer, XmppRemoteBundle> {
        // Wire/storage currently support a single peer ratchet transaction.
        // An account with other active devices needs atomic multi-device sending.
        if (wire.devices(endpoint.jid).size != 1) throw XmppDeviceUnavailable()
        return findPeer(wire) ?: throw XmppDeviceUnavailable()
    }

    private fun findPeer(wire: XmppWire): Pair<OmemoVerifiedPeer, XmppRemoteBundle>? {
        val devices = wire.devices(recipient.jid)
        if (devices.isEmpty()) return null
        val device = devices.singleOrNull() ?: throw XmppDeviceUnavailable()
        if (device > Int.MAX_VALUE.toUInt()) throw XmppDeviceUnavailable()
        val key = peerBundle(wire, recipient.jid, device) ?: throw XmppDeviceUnavailable()
        return OmemoVerifiedPeer(recipient.owner, recipient.jid, device.toInt(), key.identity) to key
    }

    private fun presentTrust(store: OmemoDeviceStore, peer: OmemoVerifiedPeer, previous: OmemoPeerTrust?) =
        XmppTrustPresentation(store.bundle().identity.fingerprint(), peer.identity.fingerprint(), previous?.identity?.fingerprint())

    companion object { private val random = SecureRandom() }

}

internal fun OmemoPublicKey.fingerprint() = bytes().drop(1).joinToString("") { "%02x".format(it.toInt() and 0xff) }
    .chunked(8).joinToString(" ")

private fun OmemoBundle.installationIdentity() = XmppInstallationIdentity(device.toUInt(), xmppBase64(identity.bytes()))

internal fun OmemoPeerTrust.matches(peer: OmemoVerifiedPeer) = device == peer.device && identity == peer.identity
private fun OmemoPeerTrust.level() = if (verified) XmppTrustLevel.Verified else XmppTrustLevel.Remembered

internal suspend fun flushXmppHeartbeat(store: OmemoDeviceStore, peer: OmemoVerifiedPeer,
                                        send: suspend (String, OmemoMessage) -> XmppAccepted?): Boolean {
    val paired = store.stagedHeartbeat(peer) ?: return true
    val origin = "omemo-heartbeat-${paired.id}"
    if (send(origin, paired.value) == null) return false
    store.confirmHeartbeat(peer, paired.id)
    return true
}

internal suspend fun transmitXmppDirect(wire: XmppWire, host: String, to: String, origin: String,
                                        envelope: XmppEncrypted, authorize: suspend () -> Unit,
                                        receipt: suspend (String, XmppEncrypted) -> XmppAccepted?): XmppAccepted? {
    receipt(origin, envelope)?.let { return it }
    authorize()
    wire.send(to, origin, envelope)
    // The following IQ is ordered after the server's append on the same stream.
    wire.barrier(host, origin)
    return receipt(origin, envelope)
}
