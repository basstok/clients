package com.basstok.app.secure

import android.content.Context
import com.basstok.app.httpsAuthenticationOrigin
import com.basstok.app.api.MaximumXmppAppPasswords
import com.basstok.app.api.XmppInstallationIdentity
import com.basstok.app.api.XmppInstallationProposal
import com.basstok.app.model.MemberIdentity
import com.basstok.app.model.strictString
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.io.File
import java.net.URI
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

private const val recordVersion = 1
private val bareJidPattern = Regex("[a-z0-9_.+-]{1,128}@[a-z0-9.-]{1,253}")
internal val omemoStoreLock = Any()
private val empty = ByteArray(0)
private val random = SecureRandom()
private val credentialReference = Regex("[a-f0-9]{64}")

private fun requireJid(jid: String) {
    require(bareJidPattern.matches(jid))
}

private fun validReference(value: String) = value.length in 1..128 && value.all { it in '!'..'~' }

private fun digest(value: ByteArray) = MessageDigest.getInstance("SHA-256").digest(value)

internal fun omemoScopeKey(vararg parts: String): String = ByteArrayOutputStream().let { bytes ->
    DataOutputStream(bytes).use { output -> parts.forEach(output::writeUTF) }
    digest(bytes.toByteArray()).joinToString("") { "%02x".format(it.toInt() and 0xff) }
}

internal class OmemoLocalDevice(
    val origin: String,
    val owner: MemberIdentity,
    val jid: String,
    val device: Int,
) {
    init {
        require(httpsAuthenticationOrigin(origin) == origin)
        requireJid(jid)
        require(device > 0)
    }
}

/** An exact contact device. Callers must establish continuity before protocol use. */
internal class OmemoVerifiedPeer(val owner: MemberIdentity, val jid: String, val device: Int,
                                 val identity: OmemoPublicKey) {
    init {
        requireJid(jid)
        require(device > 0)
    }
}

internal class OmemoReceived(val body: ByteArray, val heartbeat: OmemoEnvelope?)
internal class OmemoPending<T>(val id: String, val value: T)
internal class XmppLocalLogin(val id: String, val password: CharArray)
internal data class XmppBoundSetup(
    val proposal: XmppInstallationProposal,
    val before: Set<String>,
    val legacyId: String?,
    val previousBoundId: String? = null,
)
internal data class XmppBoundRetirement(
    val successorId: String,
    val successor: XmppInstallationIdentity,
    val previousId: String,
)
internal data class OmemoPeerTrust(val device: Int, val identity: OmemoPublicKey, val verified: Boolean)
internal class XmppEarlierDevicePending : Exception("Earlier secure submission pending")

internal fun ByteArray.omemoText(): String? =
    try { decodeToString(throwOnInvalidSequence = true) }
    catch (_: CharacterCodingException) { null }

internal fun omemoOwnerScope(origin: String, owner: MemberIdentity, jid: String) = URI(origin).let {
    arrayOf(it.host.lowercase(Locale.ROOT), (if (it.port == -1) 443 else it.port).toString(),
        owner.accountId, owner.memberId, jid)
}

/** An internal single-peer OMEMO core. Calls do disk and keystore work. */
internal class OmemoDeviceStore(context: Context, private val local: OmemoLocalDevice) {
    private val owner = omemoScopeKey(*omemoOwnerScope(local.origin, local.owner, local.jid), local.device.toString())
    private val storage = OmemoStorage(File(context.noBackupFilesDir, "omemo-v1-$owner"), owner)

    /** Make identity and prekeys durable before the caller can publish the bundle. */
    fun bundle(create: Boolean = false): OmemoBundle = transact(create) { rows ->
        val existing = rows.read("device")
        check(existing != null || (create && !rows.containsState()))
        withNative(existing ?: empty, empty) { handle ->
            if (existing == null) {
                val snapshot = checkNotNull(OmemoNative.snapshot(handle, peer = false))
                try { rows.write("device", snapshot) } finally { snapshot.fill(0) }
            }
            OmemoBundle(local.device, checkNotNull(OmemoNative.bundle(handle)))
        }
    }

    /**
     * Expose only the ciphertext committed alongside the next sending state.
     * Keep a staged stanza until the caller confirms durable server acceptance.
     */
    fun prepareSend(peer: OmemoVerifiedPeer, originId: String, body: ByteArray,
                    initial: OmemoInitialKey? = null, retainHistory: Boolean = false,
                    rememberOnFirstUse: Boolean = false): OmemoMessage {
        require(validReference(originId) && body.size in 1..OmemoMaxBody)
        val clear = body.copyOf()
        try {
            val bodyDigest = digest(clear)
            return accessPeer(peer) { rows, scope, record ->
                record.outgoing?.let {
                    check(it.id == originId && it.digest.contentEquals(bodyDigest))
                    return@accessPeer OmemoMessage.read(ByteBuffer.wrap(it.content), stored = true)
                }
                if (rememberOnFirstUse) check(readTrust(rows, peer) == null)
                withNative(deviceState(rows), record.session) { handle ->
                    val wire = checkNotNull(OmemoNative.encrypt(handle, peer.identity.bytes(), initial?.encoded(), clear))
                    val message = OmemoMessage.read(ByteBuffer.wrap(wire), stored = false)
                    val pending = Pending(originId, bodyDigest, message.encoded())
                    if (retainHistory) rows.write("$scope/draft", clear)
                    commit(rows, scope, record, handle, pending, record.incoming)
                    if (rememberOnFirstUse) saveTrust(rows, peer, verified = false)
                    message
                }
            }
        } finally { clear.fill(0) }
    }

    fun confirmSend(peer: OmemoVerifiedPeer, originId: String, archiveId: String? = null,
                    history: XmppHistoryCoordinate? = null) =
        accessPeer(peer) { rows, scope, record ->
            if (record.outgoing != null) {
                check(record.outgoing.id == originId)
                if (archiveId != null) {
                    require(isXmppArchiveId(archiveId))
                    val draft = checkNotNull(rows.read("$scope/draft"))
                    try {
                        rows.write("${contactScope(peer)}/history/$archiveId", draft)
                        check(history == null || history.mine && history.archiveId == archiveId && history.sender == local.owner)
                        history?.let { retainKnownHistory(rows, it, draft) }
                    } finally { draft.fill(0) }
                }
                rows.remove("$scope/draft")
                saveRecord(rows, scope, PeerRecord(record.identity, record.session, null, record.incoming))
            }
        }

    fun stagedSend(peer: OmemoVerifiedPeer): OmemoPending<OmemoMessage>? =
        accessPeer(peer) { _, _, record ->
            record.outgoing?.let { OmemoPending(it.id, OmemoMessage.read(ByteBuffer.wrap(it.content), stored = true)) }
        }

    /**
     * Stage authenticated plaintext and any response envelope with the next
     * receiving state. Confirm only after the caller persists the application
     * receipt and takes custody of a generated heartbeat.
     */
    fun receive(peer: OmemoVerifiedPeer, archiveId: String, message: OmemoMessage,
                rememberOnFirstUse: Boolean = false, history: XmppHistoryCoordinate? = null): OmemoReceived? {
        require(validReference(archiveId))
        if (rememberOnFirstUse) {
            require(isXmppArchiveId(archiveId))
            if (!message.envelope.prekey || message.payload().isEmpty()) return null
        }
        val wireDigest = digest(message.encoded())
        return accessPeer(peer) { rows, scope, record ->
            record.incoming?.let {
                check(!rememberOnFirstUse)
                check(it.id == archiveId && it.digest.contentEquals(wireDigest))
                return@accessPeer readReceived(it.content)
            }
            if (rememberOnFirstUse)
                check(readTrust(rows, peer) == null && record.session.isEmpty() && record.outgoing == null)
            withNative(deviceState(rows), record.session) { handle ->
                val clear = OmemoNative.decrypt(handle, peer.identity.bytes(), message.envelope.prekey,
                    message.envelope.bytes(), message.iv(), message.payload()) ?: return@withNative null
                try {
                    val received = readReceived(clear)
                    try {
                        if (rememberOnFirstUse) {
                            // Remember the identity, full message and next keys in one transaction.
                            if (received.body.isEmpty() || received.body.omemoText() == null) {
                                received.body.fill(0)
                                return@withNative null
                            }
                            retainReceived(rows, scope, peer, archiveId, received, history)
                            saveTrust(rows, peer, verified = false)
                        }
                        if (record.session.isEmpty() && message.envelope.prekey) {
                            val updated = checkNotNull(OmemoNative.snapshot(handle, peer = false))
                            try { rows.write("device", updated) } finally { updated.fill(0) }
                        }
                        val pending = if (rememberOnFirstUse) null else Pending(archiveId, wireDigest, clear)
                        commit(rows, scope, record, handle, record.outgoing, pending)
                        received
                    } catch (failure: Exception) {
                        received.body.fill(0)
                        throw failure
                    }
                } finally { clear.fill(0) }
            }
        }
    }

    fun confirmReceive(peer: OmemoVerifiedPeer, archiveId: String, retainHistory: Boolean = false,
                       history: XmppHistoryCoordinate? = null) =
        accessPeer(peer) { rows, scope, record ->
            if (record.incoming != null) {
                check(record.incoming.id == archiveId)
                if (retainHistory) {
                    require(isXmppArchiveId(archiveId))
                    val received = readReceived(record.incoming.content)
                    try { retainReceived(rows, scope, peer, archiveId, received, history) }
                    finally { received.body.fill(0) }
                }
                saveRecord(rows, scope, PeerRecord(record.identity, record.session, record.outgoing, null))
            }
        }

    private fun retainReceived(rows: OmemoStorage.Rows, scope: String, peer: OmemoVerifiedPeer, archiveId: String,
                               received: OmemoReceived, history: XmppHistoryCoordinate?) {
        if (received.body.isEmpty()) rows.write("$scope/control/$archiveId", byteArrayOf(1))
        else {
            rows.write("${contactScope(peer)}/history/$archiveId", received.body)
            check(history == null || !history.mine && history.archiveId == archiveId && history.sender == peer.owner)
            history?.let { retainKnownHistory(rows, it, received.body) }
        }
        received.heartbeat?.let { envelope ->
            check(rows.read("$scope/heartbeat") == null)
            val iv = ByteArray(12).also(random::nextBytes)
            val stanza = OmemoMessage(envelope, iv, empty).encoded()
            rows.write("$scope/heartbeat", archiveId.encodeToByteArray() + stanza)
        }
    }

    fun stagedReceive(peer: OmemoVerifiedPeer): OmemoPending<OmemoReceived>? =
        accessPeer(peer) { _, _, record ->
            record.incoming?.let { OmemoPending(it.id, readReceived(it.content)) }
        }

    fun archivedBody(peer: OmemoVerifiedPeer, archiveId: String, message: XmppEncrypted, localCopy: Boolean,
                     history: XmppHistoryCoordinate? = null): ByteArray? =
        archivedBody(peer.owner, peer.jid, archiveId, message, localCopy, history)

    fun archivedBody(owner: MemberIdentity, jid: String, archiveId: String, message: XmppEncrypted,
                     localCopy: Boolean, history: XmppHistoryCoordinate? = null): ByteArray? {
        require(isXmppArchiveId(archiveId))
        if (localCopy && message.senderDevice != local.device.toUInt()) return null
        val archivedDevice = if (localCopy) message.keys.singleOrNull()?.device else message.senderDevice
        return transact { rows ->
            val body = rows.read("${contactScope(owner, jid)}/history/$archiveId") ?:
                archivedDevice?.let { rows.read("${legacyPeerScope(owner, jid, it.toString())}/history/$archiveId") }
            if (body != null && history != null) {
                try { retainKnownHistory(rows, history, body) }
                catch (failure: Exception) {
                    body.fill(0)
                    throw failure
                }
            }
            body
        }
    }

    fun knownHistoryBatch(after: Long?): XmppHistoryBatch? =
        transact { readKnownHistoryBatch(it, after) }

    fun historyDeviceId(): String = owner

    fun sawControl(peer: OmemoVerifiedPeer, archiveId: String): Boolean {
        require(isXmppArchiveId(archiveId))
        return accessPeer(peer) { rows, scope, _ -> rows.read("$scope/control/$archiveId") != null }
    }

    fun stagedHeartbeat(peer: OmemoVerifiedPeer): OmemoPending<OmemoMessage>? = accessPeer(peer) { rows, scope, _ ->
        val saved = rows.read("$scope/heartbeat") ?: return@accessPeer null
        val input = ByteBuffer.wrap(saved)
        val received = input.bytes(64).decodeToString()
        check(isXmppArchiveId(received))
        OmemoPending(received, OmemoMessage.read(input, stored = true))
    }

    fun confirmHeartbeat(peer: OmemoVerifiedPeer, received: String) = accessPeer(peer) { rows, scope, _ ->
        val saved = checkNotNull(rows.read("$scope/heartbeat"))
        check(saved.decodeToString(0, 64) == received)
        rows.remove("$scope/heartbeat")
    }

    fun peerTrust(peer: OmemoVerifiedPeer): OmemoPeerTrust? = transact { rows ->
        readTrust(rows, peer)
    }

    fun verify(peer: OmemoVerifiedPeer, expected: OmemoPeerTrust?) = transact { rows ->
        check(readTrust(rows, peer) == expected)
        if (expected != null && (expected.device != peer.device || expected.identity != peer.identity)) {
            val previous = OmemoVerifiedPeer(peer.owner, peer.jid, expected.device, expected.identity)
            val oldScope = peerStateScope(previous)
            val legacy = legacyPeerScope(previous)
            // Any unsent protocol reply stays with the retired ratchet. It
            // cannot authorize a send to the replacement key.
            val data = rows.read(oldScope) ?: rows.read(legacy)
            if (data != null) {
                val old = try { PeerRecord.read(data) } finally { data.fill(0) }
                val pending = old.outgoing != null || old.incoming != null
                old.session.fill(0)
                old.incoming?.content?.fill(0)
                if (pending) throw XmppEarlierDevicePending()
            }
        }
        saveTrust(rows, peer, verified = true)
    }

    private fun readTrust(rows: OmemoStorage.Rows, peer: OmemoVerifiedPeer): OmemoPeerTrust? {
        val path = "${contactScope(peer)}/trust"
        val trust = rows.read(path)
        if (trust != null) {
            val encoded = ByteBuffer.wrap(trust)
            val id = encoded.int
            val flags = encoded.get().toInt()
            check(id > 0 && flags in 0..1)
            val key = OmemoPublicKey(encoded.bytes(OmemoPublicKeySize))
            check(!encoded.hasRemaining())
            return OmemoPeerTrust(id, key, flags == 1)
        }
        // Promote the prior build's explicit verification, preserving its stored device.
        val legacy = rows.read("${contactScope(peer)}/manual")
            ?: return null
        val encoded = ByteBuffer.wrap(legacy)
        val previous = OmemoVerifiedPeer(peer.owner, peer.jid, encoded.int,
            OmemoPublicKey(encoded.bytes(OmemoPublicKeySize)))
        check(!encoded.hasRemaining())
        saveTrust(rows, previous, verified = true)
        return OmemoPeerTrust(previous.device, previous.identity, verified = true)
    }

    private fun saveTrust(rows: OmemoStorage.Rows, peer: OmemoVerifiedPeer, verified: Boolean) {
        val encoded = ByteBuffer.allocate(5 + OmemoPublicKeySize).putInt(peer.device)
            .put(if (verified) 1.toByte() else 0.toByte()).put(peer.identity.bytes()).array()
        rows.write("${contactScope(peer)}/trust", encoded)
    }

    private fun contactScope(peer: OmemoVerifiedPeer) =
        contactScope(peer.owner, peer.jid)

    private fun contactScope(owner: MemberIdentity, jid: String) =
        "contact/${omemoScopeKey(owner.accountId, owner.memberId, jid)}"

    private fun legacyPeerScope(peer: OmemoVerifiedPeer) = legacyPeerScope(peer.owner, peer.jid, peer.device.toString())

    private fun legacyPeerScope(owner: MemberIdentity, jid: String, device: String) =
        omemoScopeKey(owner.accountId, owner.memberId, jid, device)

    private fun peerStateScope(peer: OmemoVerifiedPeer) =
        "${legacyPeerScope(peer)}/${omemoScopeKey(xmppBase64(peer.identity.bytes()))}"

    private fun readLogin(rows: OmemoStorage.Rows, key: String): XmppLocalLogin? {
        val saved = rows.read(key) ?: return null
        try {
            check(saved.size == 128)
            return XmppLocalLogin(saved.decodeToString(0, 64), CharArray(64) { saved[64 + it].toInt().toChar() })
        } finally { saved.fill(0) }
    }

    private fun writeLogin(rows: OmemoStorage.Rows, key: String, login: XmppLocalLogin) {
        val bytes = ByteArray(128)
        try {
            require(login.id.matches(credentialReference) && login.password.size == 64 &&
                login.password.all { it in 'a'..'f' || it in '0'..'9' })
            login.id.encodeToByteArray().copyInto(bytes)
            login.password.forEachIndexed { index, digit -> bytes[64 + index] = digit.code.toByte() }
            rows.write(key, bytes)
        } finally { bytes.fill(0) }
    }

    fun login(): XmppLocalLogin? = transact { readLogin(it, "login") }

    fun saveLogin(login: XmppLocalLogin) = transact { rows ->
        val existing = rows.read("login")
        try { check(existing == null) } finally { existing?.fill(0) }
        writeLogin(rows, "login", login)
        rows.remove("login-attempt")
    }

    fun loginAttempt(): Set<String>? = transact { rows ->
        val saved = rows.read("login-attempt") ?: return@transact null
        check(saved[0] == 1.toByte() && saved.size in 1..1 + 64 * MaximumXmppAppPasswords &&
            (saved.size - 1) % 64 == 0)
        saved.decodeToString(1).chunked(64).toSet().also { check(it.all(credentialReference::matches)) }
    }

    fun recordLoginAttempt(activeIds: List<String>) = transact { rows ->
        require(activeIds.size <= MaximumXmppAppPasswords && activeIds.all(credentialReference::matches))
        rows.write("login-attempt", byteArrayOf(1) + activeIds.joinToString("").encodeToByteArray())
    }

    fun boundSetup(): XmppBoundSetup? = transact(action = ::readBoundSetup)

    fun pendingBoundLogin(): XmppLocalLogin? = transact { readLogin(it, "bound-pending-login") }

    fun activeBoundLogin(): XmppLocalLogin? = transact { readLogin(it, "bound-login") }

    fun hasBoundSetup(): Boolean = transact { rows ->
        val active = rows.read("bound-login")
        try {
            active != null || rows.read("bound-setup") != null
        } finally { active?.fill(0) }
    }

    private fun readBoundSetup(rows: OmemoStorage.Rows): XmppBoundSetup? {
        val encoded = rows.read("bound-setup") ?: return null
        val value = JSONObject(encoded.decodeToString(throwOnInvalidSequence = true))
        val prior = value.getJSONArray("before")
        check(value.getInt("version") == 1 && prior.length() <= MaximumXmppAppPasswords)
        val ids = List(prior.length()) { (prior.get(it) as String).also { id ->
            check(credentialReference.matches(id))
        } }.toSet()
        check(ids.size == prior.length())
        val legacyId = if (value.has("legacy_id")) value.strictString("legacy_id") else null
        val previousBoundId = if (value.has("previous_bound_id")) value.strictString("previous_bound_id") else null
        check(legacyId == null || credentialReference.matches(legacyId))
        val proposal = XmppInstallationProposal.fromJson(value.getJSONObject("proposal"))
        check(previousBoundId == null || (legacyId == null && credentialReference.matches(previousBoundId) &&
            previousBoundId in ids && proposal.previous != null && proposal.previous != proposal.device))
        return XmppBoundSetup(proposal, ids, legacyId, previousBoundId)
    }

    /** Record the exact proposal and observed owner credentials before its one-time HTTPS issuance. */
    fun recordBoundSetup(setup: XmppBoundSetup) = transact { rows ->
        val pending = rows.read("bound-pending-login")
        try { check(pending == null) } finally { pending?.fill(0) }
        require(setup.before.size <= MaximumXmppAppPasswords && setup.before.all(credentialReference::matches))
        val value = JSONObject().put("version", 1).put("proposal", setup.proposal.json())
            .put("before", JSONArray(setup.before))
        setup.legacyId?.let { value.put("legacy_id", it) }
        setup.previousBoundId?.let {
            require(setup.legacyId == null && it in setup.before && setup.proposal.previous != null &&
                setup.proposal.previous != setup.proposal.device)
            value.put("previous_bound_id", it)
        }
        rows.write("bound-setup", value.toString().encodeToByteArray())
    }

    fun savePendingBoundLogin(setup: XmppBoundSetup, login: XmppLocalLogin) = transact { rows ->
        check(readBoundSetup(rows) == setup && login.id !in setup.before)
        val pending = rows.read("bound-pending-login")
        try { check(pending == null) } finally { pending?.fill(0) }
        writeLogin(rows, "bound-pending-login", login)
    }

    fun clearPendingBoundLogin(setup: XmppBoundSetup, id: String) = transact { rows ->
        check(readBoundSetup(rows) == setup)
        val pending = checkNotNull(readLogin(rows, "bound-pending-login"))
        try { check(pending.id == id) } finally { pending.password.fill('\u0000') }
        rows.remove("bound-pending-login")
    }

    fun clearUnissuedBoundSetup(setup: XmppBoundSetup) = transact { rows ->
        check(readBoundSetup(rows) == setup)
        val pending = rows.read("bound-pending-login")
        try { check(pending == null) } finally { pending?.fill(0) }
        rows.remove("bound-setup")
    }

    fun abandonInactiveBoundSetup(setup: XmppBoundSetup, id: String) = transact { rows ->
        check(readBoundSetup(rows) == setup)
        val pending = checkNotNull(readLogin(rows, "bound-pending-login"))
        try { check(pending.id == id) } finally { pending.password.fill('\u0000') }
        rows.remove("bound-pending-login")
        rows.remove("bound-setup")
    }

    /** The caller has independently read back this credential's exact active device and public key. */
    fun activateBoundLogin(setup: XmppBoundSetup, id: String) = transact { rows ->
        check(readBoundSetup(rows) == setup)
        val pending = checkNotNull(readLogin(rows, "bound-pending-login"))
        try {
            check(pending.id == id)
            writeLogin(rows, "bound-login", pending)
        } finally { pending.password.fill('\u0000') }
        setup.legacyId?.let { legacyId ->
            val legacy = checkNotNull(readLogin(rows, "login"))
            try { check(legacy.id == legacyId && legacyId != id) }
            finally { legacy.password.fill('\u0000') }
            rows.write("bound-retire-legacy", legacyId.encodeToByteArray())
            rows.remove("login")
        }
        val earlier = readBoundRetirement(rows)
        val previousId = setup.previousBoundId ?: earlier?.previousId
        if (previousId != null) {
            check(previousId != id && (earlier == null ||
                setup.previousBoundId == null && setup.proposal.previous == earlier.successor))
            val value = JSONObject().put("version", 1).put("successor_id", id)
                .put("successor", setup.proposal.device.json()).put("previous_id", previousId)
            rows.write("bound-retire-installation", value.toString().encodeToByteArray())
        }
        rows.remove("bound-pending-login")
        rows.remove("bound-setup")
        rows.remove("login-attempt")
        rows.write("published", byteArrayOf(1))
    }

    fun retiringLegacyLogin(): String? = transact { rows ->
        rows.read("bound-retire-legacy")?.decodeToString()?.also { check(credentialReference.matches(it)) }
    }

    fun finishLegacyRetirement(id: String) = transact { rows ->
        check(rows.read("bound-retire-legacy")?.decodeToString() == id)
        rows.remove("bound-retire-legacy")
    }

    fun boundRetirement(): XmppBoundRetirement? = transact(action = ::readBoundRetirement)

    fun finishBoundRetirement(pending: XmppBoundRetirement) = transact { rows ->
        if (readBoundRetirement(rows) == pending) rows.remove("bound-retire-installation")
    }

    private fun readBoundRetirement(rows: OmemoStorage.Rows): XmppBoundRetirement? {
        val encoded = rows.read("bound-retire-installation") ?: return null
        val value = JSONObject(encoded.decodeToString(throwOnInvalidSequence = true))
        val successorId = value.strictString("successor_id")
        val previousId = value.strictString("previous_id")
        check(value.getInt("version") == 1 && successorId != previousId &&
            credentialReference.matches(successorId) && credentialReference.matches(previousId))
        return XmppBoundRetirement(successorId,
            XmppInstallationIdentity.fromJson(value.getJSONObject("successor")), previousId)
    }

    fun canReplaceFromFreshDevice(): Boolean = transact { rows ->
        val legacy = rows.read("login")
        try {
            legacy == null && rows.read("login-attempt") == null && rows.read("published") == null
        } finally { legacy?.fill(0) }
    }

    private fun readReceived(clear: ByteArray): OmemoReceived {
        val input = ByteBuffer.wrap(clear)
        val heartbeat = OmemoEnvelope.read(input)
        return OmemoReceived(input.bytes(input.remaining()), heartbeat)
    }

    private fun deviceState(rows: OmemoStorage.Rows) = checkNotNull(rows.read("device"))

    private fun <T> withNative(deviceState: ByteArray, peerState: ByteArray, action: (Long) -> T): T {
        val handle = try { OmemoNative.open(deviceState, peerState) } finally { deviceState.fill(0) }
        check(handle != 0L)
        return try { action(handle) } finally { OmemoNative.close(handle) }
    }

    private fun <T> accessPeer(peer: OmemoVerifiedPeer, action: (OmemoStorage.Rows, String, PeerRecord) -> T): T {
        require(peer.jid != local.jid || peer.device != local.device)
        return transact { rows ->
            val scope = peerStateScope(peer)
            var data = rows.read(scope)
            if (data == null) {
                val legacy = legacyPeerScope(peer)
                val previous = rows.read(legacy)
                if (previous != null) {
                    val stored = PeerRecord.read(previous)
                    val matches = stored.identity == peer.identity
                    stored.session.fill(0)
                    stored.incoming?.content?.fill(0)
                    if (matches) {
                        rows.write(scope, previous)
                        for (suffix in listOf("draft", "heartbeat")) rows.read("$legacy/$suffix")?.let { saved ->
                            try { rows.write("$scope/$suffix", saved) } finally { saved.fill(0) }
                        }
                        rows.remove(legacy)
                        rows.remove("$legacy/draft")
                        rows.remove("$legacy/heartbeat")
                        data = previous
                    } else previous.fill(0)
                }
            }
            val record = if (data == null) PeerRecord(peer.identity, empty, null, null) else {
                try { PeerRecord.read(data) } finally { data.fill(0) }
            }
            try {
                check(record.identity == peer.identity)
                action(rows, scope, record)
            } finally {
                record.session.fill(0)
                record.incoming?.content?.fill(0)
            }
        }
    }

    private fun <T> transact(create: Boolean = false, action: (OmemoStorage.Rows) -> T): T =
        synchronized(omemoStoreLock) { storage.transact(create, action) }

    private fun commit(rows: OmemoStorage.Rows, scope: String, record: PeerRecord, handle: Long,
                       outgoing: Pending?, incoming: Pending?) {
        val snapshot = checkNotNull(OmemoNative.snapshot(handle, peer = true))
        try { saveRecord(rows, scope, PeerRecord(record.identity, snapshot, outgoing, incoming)) }
        finally { snapshot.fill(0) }
    }
}

private class Pending(val id: String, val digest: ByteArray, val content: ByteArray) {
    companion object {
        fun read(input: ByteBuffer): Pending? {
            val idSize = input.short.toInt()
            if (idSize == 0) return null
            check(idSize in 1..128)
            val id = input.bytes(idSize).decodeToString(throwOnInvalidSequence = true)
            check(validReference(id))
            val digest = input.bytes(32)
            val size = input.int
            check(size in 1..OmemoMaxBody + OmemoMaxKey + 32)
            return Pending(id, digest, input.bytes(size))
        }
    }
}

private class PeerRecord(val identity: OmemoPublicKey, val session: ByteArray,
                         val outgoing: Pending?, val incoming: Pending?) {
    companion object {
        fun read(data: ByteArray): PeerRecord {
            val input = ByteBuffer.wrap(data)
            check(input.get().toInt() == recordVersion)
            val identity = OmemoPublicKey(input.bytes(OmemoPublicKeySize))
            val size = input.int
            check(size in 1..OmemoMaxState)
            val session = input.bytes(size)
            val pending = Pending.read(input)
            val received = Pending.read(input)
            check(!input.hasRemaining())
            return PeerRecord(identity, session, pending, received)
        }
    }
}

private fun saveRecord(rows: OmemoStorage.Rows, scope: String, peer: PeerRecord) {
    val size = 1 + OmemoPublicKeySize + 4 + peer.session.size +
        (peer.outgoing?.content?.size ?: 0) + (peer.incoming?.content?.size ?: 0) + 2 * (128 + 2 + 32 + 4)
    val bytes = ByteArray(size)
    val output = ByteBuffer.wrap(bytes)
    output.put(recordVersion.toByte()).put(peer.identity.bytes()).putInt(peer.session.size).put(peer.session)
    for (pending in listOf(peer.outgoing, peer.incoming)) {
        if (pending == null) {
            output.putShort(0)
        } else {
            val id = pending.id.encodeToByteArray()
            output.putShort(id.size.toShort()).put(id).put(pending.digest)
                .putInt(pending.content.size).put(pending.content)
        }
    }
    val clear = bytes.copyOf(output.position())
    try { rows.write(scope, clear) } finally {
        bytes.fill(0)
        clear.fill(0)
    }
}
