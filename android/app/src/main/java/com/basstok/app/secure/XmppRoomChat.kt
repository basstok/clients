package com.basstok.app.secure

import com.basstok.app.PresentationAuthorityFence
import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.XmppRoom
import com.basstok.app.api.XmppRoomLocator
import com.basstok.app.api.acceptXmppRoom
import com.basstok.app.api.changeXmppRoomMember
import com.basstok.app.api.validHostedXmppJid
import com.basstok.app.api.xmppAccepted
import com.basstok.app.api.xmppRoom
import com.basstok.app.api.xmppRoomAccepted
import com.basstok.app.model.MemberIdentity
import java.security.SecureRandom
import java.time.Instant
import kotlinx.coroutines.CancellationException

internal class XmppRoomSelection(val room: XmppRoom, val owner: MemberIdentity, val fence: PresentationAuthorityFence,
                                 val chat: XmppRoomChat, val names: Map<MemberIdentity, String>)
internal data class XmppRoomLine(val id: String, val at: Instant, val sender: MemberIdentity?, val mine: Boolean,
                                 val text: String?)
internal data class XmppRoomReading(val room: XmppRoom, val lines: List<XmppRoomLine>, val earlier: String?,
                                    val later: String?, val through: String?,
                                    val pending: Boolean, val draft: String?, val reviews: List<XmppRoomDeviceReview>)
internal enum class XmppRoomSendResult { Accepted, AwaitingReceipt, EarlierSubmission, MembershipChanged, DevicesChanged }
internal class XmppRoomMembershipChanged : Exception("Group membership changed")
internal class XmppRoomDevicesChanged : Exception("Group devices changed")


internal class XmppRoomChat(private val api: BasstokApi, private val installation: XmppInstallation,
                            private val owner: MemberIdentity, val locator: XmppRoomLocator) {
    private val endpoint get() = installation.endpoint

    fun close() = installation.close()

    suspend fun metadata(): XmppRoom {
        installation.requireHistoryAuthority()
        return api.xmppRoom(owner, endpoint, locator).also { installation.requireHistoryAuthority() }
    }

    suspend fun accept(invitation: String): XmppRoom {
        val room = metadata()
        if (room.invitation != invitation) throw XmppRoomMembershipChanged()
        return api.acceptXmppRoom(owner, endpoint, room).also { installation.requireHistoryAuthority() }
    }

    suspend fun changeMember(member: MemberIdentity, remove: Boolean): XmppRoom =
        api.changeXmppRoomMember(owner, endpoint, metadata(), member, remove).also {
            installation.requireHistoryAuthority()
        }

    suspend fun refresh(after: String? = null, approved: Set<String> = emptySet()): XmppRoomReading =
        read(after, before = null, older = false, approved = approved)

    suspend fun earlier(before: String? = null, approved: Set<String> = emptySet()): XmppRoomReading =
        read(after = null, before = before, older = true, approved = approved)

    private suspend fun read(after: String?, before: String?, older: Boolean,
                             approved: Set<String>): XmppRoomReading {
        val room = metadata()
        if (!room.joined) return XmppRoomReading(room, emptyList(), null, null, null, false, null, emptyList())
        return installation.operate(createIfAbsent = true) { store, wire, local ->
            store.stagedRoomSend(locator)?.let { pending ->
                // Reading must stay available even when the sent lookup is
                // temporarily unavailable. Keep the staged submission in its vault.
                try { confirm(store, pending) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { Unit }
            }
            val selected = metadata()
            if (selected.revision != room.revision) throw XmppRoomMembershipChanged()
            store.markRoomMembers(locator, selected.members)
            val storedCursor = store.roomReadCursor(locator)
            val cursor = after ?: storedCursor
            val page = if (older) wire.readRoomArchive(selected, endpoint.host, before = before) else try {
                wire.readRoomArchive(selected, endpoint.host, after = cursor, fromBeginning = cursor == null)
            } catch (failure: XmppProtocolFailure) {
                // On rejoin the previous cursor can precede today's authorized
                // archive range. The beginning is selected again by the server.
                if (after != null || cursor == null) throw failure
                wire.readRoomArchive(selected, endpoint.host, fromBeginning = true)
            }
            val reviews = mutableListOf<XmppRoomDeviceReview>()
            var through: String? = null
            var unresolved = false
            val lines = page.items.map { row ->
                val member = selected.members.firstOrNull { it.jid == row.from }?.member
                val mine = row.from == local.jid
                var text = store.archivedRoomBody(locator, row)
                var deferred = false
                if (text == null && !(mine && row.content.senderDevice == local.device.toUInt()) &&
                    row.content.keys.any { it.device == local.device.toUInt() }) {
                    val peer = if (member == null) store.knownRoomPeer(locator, row.from, row.content.senderDevice)
                        else currentPeer(wire, member, row.from, row.content.senderDevice)
                            ?: store.knownRoomPeer(locator, row.from, row.content.senderDevice)
                    if (peer != null) {
                        try {
                            if (flushHeartbeat(store, wire, local, peer))
                                text = store.receiveRoom(locator, row, peer, approved)
                            else deferred = true
                        } catch (changed: XmppRoomReviewRequired) {
                            reviews += changed.devices
                            deferred = true
                        } catch (_: XmppProtocolFailure) { deferred = true }
                        catch (_: ApiFailure) { deferred = true }
                    }
                }
                if (deferred) unresolved = true
                if (!unresolved) through = row.id
                XmppRoomLine(row.id, row.at, member, mine, text)
            }
            try { installation.ensurePublished(wire, store.bundle()) }
            catch (_: XmppProtocolFailure) { /* The authenticated local rows remain readable. */ }
            installation.requireHistoryAuthority()
            val latest = metadata()
            if (latest.revision != selected.revision) throw XmppRoomMembershipChanged()
            if (!older && (after == null || after == storedCursor)) through?.let { store.saveRoomReadCursor(locator, it) }
            XmppRoomReading(latest, lines, page.continuation.takeIf { older },
                page.continuation.takeUnless { older }, through,
                store.stagedRoomSend(locator) != null, store.roomDraft(locator), reviews.distinctBy { it.binding })
        }
    }

    suspend fun send(text: String?, authored: XmppRoom, approved: Set<String> = emptySet()): XmppRoomSendResult {
        require(authored.locator == locator && authored.joined)
        installation.requireHistoryAuthority()
        return installation.operate(createIfAbsent = true) { store, wire, local ->
            val existing = store.stagedRoomSend(locator)
            if (existing != null) {
                val confirmed = attempt { confirm(store, existing) }
                if (confirmed == true) return@operate if (text == null) XmppRoomSendResult.Accepted else
                    XmppRoomSendResult.EarlierSubmission
                if (confirmed == null || text != null) return@operate if (text == null) XmppRoomSendResult.AwaitingReceipt
                    else XmppRoomSendResult.EarlierSubmission
            }

            val selected = metadata()
            val expectedRevision = existing?.revision ?: authored.revision
            if (selected.revision != expectedRevision || selected.members.size < 2 || selected.pending.isNotEmpty()) {
                if (existing != null && selected.revision > expectedRevision) {
                    when (attempt { confirm(store, existing) }) {
                        true -> return@operate XmppRoomSendResult.Accepted
                        false -> store.finishRoomSend(locator, existing, archiveId = null)
                        null -> return@operate XmppRoomSendResult.AwaitingReceipt
                    }
                }
                return@operate XmppRoomSendResult.MembershipChanged
            }
            val devices = completeDevices(store, wire, local, selected)
            if (existing != null && existing.devicesSha256 != roomDeviceSelection(local, store.bundle().identity, devices)) {
                if (attempt { confirm(store, existing) } == true) return@operate XmppRoomSendResult.Accepted
                // The device set can recur under the same membership revision.
                // Keep reconciling this origin and do not stage a competing send.
                return@operate XmppRoomSendResult.DevicesChanged
            }
            val reviews = store.roomDeviceReviews(devices, approved)
            if (reviews.isNotEmpty()) throw XmppRoomReviewRequired(reviews)
            if (existing == null) for (device in devices) {
                if (!flushHeartbeat(store, wire, local, device.peer)) throw XmppEarlierDevicePending()
            }
            if (metadata() != selected) return@operate XmppRoomSendResult.MembershipChanged
            val pending = existing ?: text?.let {
                require(it.isNotBlank())
                val clear = it.encodeToByteArray()
                try { store.stageRoomSend(locator, selected.revision, devices, approved, clear) }
                finally { clear.fill(0) }
            } ?: return@operate XmppRoomSendResult.Accepted
            val accepted = attempt {
                installation.requireHistoryAuthority()
                wire.joinRoom(selected, endpoint.host, pending.nick)
                wire.sendRoom(selected, endpoint.host, pending.origin, pending.revision, pending.devicesSha256, pending.content)
                confirm(store, pending)
            }
            if (accepted == true) XmppRoomSendResult.Accepted else XmppRoomSendResult.AwaitingReceipt
        }
    }

    private suspend fun confirm(store: OmemoDeviceStore, pending: XmppPendingRoomSend): Boolean {
        installation.requireHistoryAuthority()
        val receipt = api.xmppRoomAccepted(endpoint, locator, pending.origin, pending.revision,
            pending.devicesSha256, pending.content) ?: return false
        installation.requireHistoryAuthority()
        store.finishRoomSend(locator, pending, receipt.id)
        return true
    }

    private suspend fun attempt(action: suspend () -> Boolean): Boolean? =
        try { action() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }

    private suspend fun flushHeartbeat(store: OmemoDeviceStore, wire: XmppWire, local: OmemoLocalDevice,
                                       peer: OmemoVerifiedPeer): Boolean =
        flushXmppHeartbeat(store, peer) { origin, message ->
            val content = XmppEncrypted.single(local.device, peer.device, message)
            transmitXmppDirect(wire, endpoint.host, peer.jid, origin, content,
                installation::requireHistoryAuthority) { id, envelope -> api.xmppAccepted(peer.jid, id, envelope) }
        }

    private fun completeDevices(store: OmemoDeviceStore, wire: XmppWire, local: OmemoLocalDevice,
                                room: XmppRoom): List<XmppRoomDevice> {
        val identity = store.bundle().identity
        val selected = mutableSetOf<UInt>()
        val peers = mutableListOf<XmppRoomDevice>()
        for (member in room.members) {
            val published = wire.devices(member.jid)
            if (published.isEmpty()) throw XmppDeviceUnavailable()
            for (id in published) {
                if (!selected.add(id)) throw XmppRoomDevicesChanged()
                val bundle = wire.bundle(member.jid, id) ?: throw XmppDeviceUnavailable()
                if (id == local.device.toUInt()) {
                    if (member.member != owner || member.jid != local.jid || bundle.identity != identity)
                        throw XmppIdentityChanged()
                } else {
                    val peer = OmemoVerifiedPeer(member.member, member.jid, id.toInt(), bundle.identity)
                    peers += XmppRoomDevice(peer, bundle.initial(random.nextInt(bundle.prekeys.size)))
                }
            }
        }
        if (local.device.toUInt() !in selected || peers.isEmpty()) throw XmppDeviceUnavailable()
        return peers.sortedBy { it.peer.device.toUInt() }
    }

    private fun currentPeer(wire: XmppWire, member: MemberIdentity, jid: String, device: UInt): OmemoVerifiedPeer? =
        try {
            if (device in wire.devices(jid)) wire.bundle(jid, device)?.let {
                OmemoVerifiedPeer(member, jid, device.toInt(), it.identity)
            } else null
        } catch (_: XmppPepUnavailable) { null }

    companion object { private val random = SecureRandom() }
}

internal fun roomDeviceSelection(local: OmemoLocalDevice, identity: OmemoPublicKey, devices: List<XmppRoomDevice>): String {
    val sender = Triple(local.device.toUInt(), local.jid, identity)
    val selected = devices.map { Triple(it.peer.device.toUInt(), it.peer.jid, it.peer.identity) } + sender
    return roomDeviceSetDigest(selected, local.jid.substringAfter('@'))
}

internal fun roomDeviceSetDigest(devices: List<Triple<UInt, String, OmemoPublicKey>>, host: String): String {
    require(devices.size in 1..XmppMaximumRoomDevices && devices.map { it.first }.distinct().size == devices.size)
    val transcript = buildString {
        append("basstok-xmpp-room-device-set-v1\n")
        for ((id, jid, identity) in devices.sortedBy { it.first }) {
            require(id > 0u && validHostedXmppJid(jid) && jid.substringAfter('@') == host)
            append(id).append('\t').append(jid.substringBefore('@')).append('\t')
                .append(xmppBase64(identity.bytes())).append('\n')
        }
    }
    return knownHistoryDigest(transcript.encodeToByteArray())
}
