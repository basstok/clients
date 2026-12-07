package com.basstok.app.secure

import android.content.Context
import com.basstok.app.PresentationAuthorityFence
import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.MaximumXmppAppPasswords
import com.basstok.app.api.XmppAccountEndpoint
import com.basstok.app.api.XmppRecipient
import com.basstok.app.api.createXmppAppPassword
import com.basstok.app.api.revokeXmppAppPassword
import com.basstok.app.api.xmppAppPasswords
import com.basstok.app.api.xmppRecipient
import com.basstok.app.model.DirectRecipientInput
import com.basstok.app.model.MemberIdentity
import java.security.SecureRandom
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal class XmppChatSelection(val title: String, val fence: PresentationAuthorityFence, val chat: XmppPrivateChat,
                                 val conversationId: String? = null)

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
internal enum class XmppSendResult { Accepted, AwaitingReceipt, EarlierSubmissionAwaitingReceipt }

/** The signed-in installation and its scoped XMPP credential. */
internal class XmppInstallation(
    context: Context,
    private val api: BasstokApi,
    private val owner: MemberIdentity,
    val endpoint: XmppAccountEndpoint,
    private val connectStream: (XmppAccountEndpoint, CharArray) -> XmppStream,
) {
    suspend fun publish() = operate(createIfAbsent = true) { _, _, _ -> Unit }

    private val context = context.applicationContext
    private val activeStream = java.util.concurrent.atomic.AtomicReference<XmppStream?>()
    @Volatile private var closed = false

    fun close() {
        closed = true
        runCatching { activeStream.getAndSet(null)?.close() }
    }

    suspend fun requireCurrent() {
        currentCoroutineContext().ensureActive()
        if (closed) throw CancellationException()
    }

    suspend fun <T> operate(
        retryCredentialSetup: Boolean = false,
        createIfAbsent: Boolean = false,
        action: suspend (OmemoDeviceStore, XmppWire, OmemoLocalDevice) -> T,
    ): T = withContext(Dispatchers.IO) {
        lock.withLock {
            requireCurrent()
            val install = installStorage(context, api.baseUrl, owner)
            val id = synchronized(omemoStoreLock) {
                install.transact(create = true) { rows ->
                    val key = "id/${endpoint.jid}"
                    val existing = rows.read(key)
                    if (existing != null) {
                        check(existing.size == 4)
                        java.nio.ByteBuffer.wrap(existing).int.also { check(it > 0) }
                    } else {
                        val allocated = random.nextInt(Int.MAX_VALUE - 1) + 1
                        rows.write(key, java.nio.ByteBuffer.allocate(4).putInt(allocated).array())
                        allocated
                    }
                }
            }
            val local = OmemoLocalDevice(api.baseUrl, owner, endpoint.jid, id)
            val store = OmemoDeviceStore(context, local)
            store.bundle(create = true)
            val credential = credential(store, retryCredentialSetup)
            try {
                requireCurrent()
                connectStream(endpoint, credential.password).use { stream ->
                    activeStream.set(stream)
                    try {
                        requireCurrent()
                        val wire = XmppWire(stream, endpoint.jid)
                        if (createIfAbsent) ensurePublished(wire, store.bundle())
                        requireCurrent()
                        action(store, wire, local)
                    } finally { activeStream.compareAndSet(stream, null) }
                }
            } finally { credential.password.fill('\u0000') }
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
            wire.publishFirstDevice(local)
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
    private val readAcceptance: suspend BasstokApi.(String, String, XmppEncrypted) -> String?,
    private val peerBundle: (XmppWire, String, UInt) -> XmppRemoteBundle?,
) {
    private val endpoint get() = installation.endpoint
    fun close() = installation.close()
    private suspend fun requireCurrent() = installation.requireCurrent()

    suspend fun open(retryCredentialSetup: Boolean = false, after: String? = null): XmppChatOpening =
        operate(retryCredentialSetup, activePeer = input != null) { store, wire, local ->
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

    suspend fun refresh(before: String? = null): XmppChatPage = operate(activePeer = input != null) { store, wire, local ->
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
            if (receipt != null) store.confirmSend(peer, pending.id, receipt)
            if (receipt != null) XmppSendResult.Accepted else XmppSendResult.AwaitingReceipt
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // The durable staging row already owns this exact user submission.
            XmppSendResult.AwaitingReceipt
        }
    }

    private suspend fun transmit(wire: XmppWire, local: OmemoLocalDevice, peer: OmemoVerifiedPeer,
                                 origin: String, message: OmemoMessage): String? {
        val expected = XmppEncrypted.single(local.device, peer.device, message)
        api.readAcceptance(recipient.jid, origin, expected)?.let { return it }
        requireCurrent()
        wire.send(recipient.jid, origin, expected)
        // The following IQ is ordered after the server's append on the same stream.
        wire.barrier(endpoint.host, origin)
        return api.readAcceptance(recipient.jid, origin, expected)
    }

    private suspend fun reconcileEarlierDevice(store: OmemoDeviceStore, peer: OmemoVerifiedPeer,
                                               saved: OmemoPeerTrust, local: OmemoLocalDevice) {
        val old = OmemoVerifiedPeer(peer.owner, peer.jid, saved.device, saved.identity)
        retainStagedReceive(store, old)
        store.stagedSend(old)?.let { pending ->
            val content = XmppEncrypted.single(local.device, old.device, pending.value)
            val archive = api.readAcceptance(peer.jid, pending.id, content) ?: throw XmppEarlierDevicePending()
            store.confirmSend(old, pending.id, archive)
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
                                       peer: OmemoVerifiedPeer): Boolean {
        val paired = store.stagedHeartbeat(peer) ?: return true
        // A received archive ID is stable in this owner's own archive.
        val origin = "omemo-heartbeat-${paired.id}"
        if (transmit(wire, local, peer, origin, paired.value) == null) return false
        store.confirmHeartbeat(peer, paired.id)
        return true
    }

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
            var clear = if (control) null else store.archivedBody(peer, row.id, row.content, mine)
            if (canReceive && clear == null && !mine && row.content.senderDevice == peer.device.toUInt()) {
                requireCurrent()
                val remember = currentLevel == XmppTrustLevel.FirstUse
                row.content.forDevice(local.device)?.let { body ->
                    val received = store.receive(peer, row.id, body, rememberOnFirstUse = remember)
                    if (received != null) {
                        clear = received.body
                        try {
                            if (remember) currentLevel = XmppTrustLevel.Remembered
                            else store.confirmReceive(peer, row.id, retainHistory = true)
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
            val clear = store.archivedBody(recipient.owner, recipient.jid, row.id, row.content, mine)
            try { XmppChatLine(row.id, row.at, mine, clear?.omemoText()) } finally { clear?.fill(0) }
        }
        return XmppChatPage(lines, page.continuation, false, XmppTrustLevel.FirstUse, "", canCompose = false)
    }

    private suspend fun <T> operate(retryCredentialSetup: Boolean = false,
                                    activePeer: Boolean = false,
                                    action: suspend (OmemoDeviceStore, XmppWire, OmemoLocalDevice) -> T): T {
        requireCurrent()
        if (activePeer && input != null) {
            val current = try { api.xmppRecipient(input) } catch (failure: ApiFailure) {
                if (failure.status in listOf(401, 403, 404)) throw XmppAccessUnavailable()
                throw failure
            }
            if (current.jid != recipient.jid || current.owner != recipient.owner) throw XmppIdentityChanged()
        }
        return installation.operate(retryCredentialSetup, createIfAbsent = input != null || activePeer, action = action)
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

    private fun OmemoVerifiedPeer.binding() = omemoScopeKey(owner.accountId, owner.memberId, jid,
        device.toString(), xmppBase64(identity.bytes()))

    companion object { private val random = SecureRandom() }

}

private fun OmemoPublicKey.fingerprint() = bytes().drop(1).joinToString("") { "%02x".format(it.toInt() and 0xff) }
    .chunked(8).joinToString(" ")

private fun OmemoPeerTrust.matches(peer: OmemoVerifiedPeer) = device == peer.device && identity == peer.identity
private fun OmemoPeerTrust.level() = if (verified) XmppTrustLevel.Verified else XmppTrustLevel.Remembered
