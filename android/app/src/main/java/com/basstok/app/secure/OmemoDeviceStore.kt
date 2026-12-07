package com.basstok.app.secure

import android.content.Context
import com.basstok.app.httpsAuthenticationOrigin
import com.basstok.app.model.MemberIdentity
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.io.File
import java.net.URI
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Locale

private const val recordVersion = 1
private val bareJidPattern = Regex("[a-z0-9_.+-]{1,128}@[a-z0-9.-]{1,253}")
private val storeLock = Any()
private val empty = ByteArray(0)

private fun requireJid(jid: String) {
    require(bareJidPattern.matches(jid))
}

private fun validReference(value: String) = value.length in 1..128 && value.all { it in '!'..'~' }

private fun digest(value: ByteArray) = MessageDigest.getInstance("SHA-256").digest(value)

private fun scopeKey(vararg parts: String): String = ByteArrayOutputStream().let { bytes ->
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

/** The caller has checked the contact and verified this exact identity out of band. */
internal class OmemoVerifiedPeer(val owner: MemberIdentity, val jid: String, val device: Int,
                                 val identity: OmemoPublicKey) {
    init {
        requireJid(jid)
        require(device > 0)
    }
}

internal class OmemoReceived(val body: ByteArray, val heartbeat: OmemoEnvelope?)
internal class OmemoPending<T>(val id: String, val value: T)

/** An internal single-peer OMEMO core. Calls do disk and keystore work. */
internal class OmemoDeviceStore(context: Context, private val local: OmemoLocalDevice) {
    private val origin = URI(local.origin)
    private val owner = scopeKey(origin.host.lowercase(Locale.ROOT),
        (if (origin.port == -1) 443 else origin.port).toString(), local.owner.accountId, local.owner.memberId,
        local.jid, local.device.toString())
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
                    initial: OmemoInitialKey? = null): OmemoMessage {
        require(validReference(originId) && body.size in 1..OmemoMaxBody)
        val clear = body.copyOf()
        try {
            val bodyDigest = digest(clear)
            return accessPeer(peer) { rows, scope, record ->
                record.outgoing?.let {
                    check(it.id == originId && it.digest.contentEquals(bodyDigest))
                    return@accessPeer OmemoMessage.read(ByteBuffer.wrap(it.content), stored = true)
                }
                withNative(deviceState(rows), record.session) { handle ->
                    val wire = checkNotNull(OmemoNative.encrypt(handle, peer.identity.bytes(), initial?.encoded(), clear))
                    val message = OmemoMessage.read(ByteBuffer.wrap(wire), stored = false)
                    val pending = Pending(originId, bodyDigest, message.encoded())
                    commit(rows, scope, record, handle, pending, record.incoming)
                    message
                }
            }
        } finally { clear.fill(0) }
    }

    fun confirmSend(peer: OmemoVerifiedPeer, originId: String) =
        accessPeer(peer) { rows, scope, record ->
            if (record.outgoing != null) {
                check(record.outgoing.id == originId)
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
    fun receive(peer: OmemoVerifiedPeer, archiveId: String, message: OmemoMessage): OmemoReceived? {
        require(validReference(archiveId))
        val wireDigest = digest(message.encoded())
        return accessPeer(peer) { rows, scope, record ->
            record.incoming?.let {
                check(it.id == archiveId && it.digest.contentEquals(wireDigest))
                return@accessPeer readReceived(it.content)
            }
            withNative(deviceState(rows), record.session) { handle ->
                val clear = OmemoNative.decrypt(handle, peer.identity.bytes(), message.envelope.prekey,
                    message.envelope.bytes(), message.iv(), message.payload()) ?: return@withNative null
                try {
                    if (record.session.isEmpty() && message.envelope.prekey) {
                        val updated = checkNotNull(OmemoNative.snapshot(handle, peer = false))
                        try { rows.write("device", updated) } finally { updated.fill(0) }
                    }
                    commit(rows, scope, record, handle, record.outgoing, Pending(archiveId, wireDigest, clear))
                    readReceived(clear)
                } finally { clear.fill(0) }
            }
        }
    }

    fun confirmReceive(peer: OmemoVerifiedPeer, archiveId: String) =
        accessPeer(peer) { rows, scope, record ->
            if (record.incoming != null) {
                check(record.incoming.id == archiveId)
                saveRecord(rows, scope, PeerRecord(record.identity, record.session, record.outgoing, null))
            }
        }

    fun stagedReceive(peer: OmemoVerifiedPeer): OmemoPending<OmemoReceived>? =
        accessPeer(peer) { _, _, record ->
            record.incoming?.let { OmemoPending(it.id, readReceived(it.content)) }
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
        val scope = scopeKey(peer.owner.accountId, peer.owner.memberId, peer.jid, peer.device.toString())
        return transact { rows ->
            val data = rows.read(scope)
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
        synchronized(storeLock) { storage.transact(create, action) }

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
