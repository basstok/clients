package com.basstok.app.secure

import com.basstok.app.api.XmppInstallationIdentity
import com.basstok.app.api.XmppRoom
import com.basstok.app.api.validHostedXmppJid
import com.basstok.app.api.validXmppRoomTitle
import java.time.Instant
import java.util.UUID

internal const val XmppOmemo = "eu.siacs.conversations.axolotl"
private const val pubsub = "http://jabber.org/protocol/pubsub"
private const val archive = "urn:xmpp:mam:2"
private const val rsm = "http://jabber.org/protocol/rsm"
private const val forwarded = "urn:xmpp:forward:0"
private const val stanzaIds = "urn:xmpp:sid:0"
private const val deviceList = "$XmppOmemo.devicelist"
private const val bundlePrefix = "$XmppOmemo.bundles:"
private const val discoInfo = "http://jabber.org/protocol/disco#info"
private const val ownDevice = "urn:basstok:xmpp:own-device:0"
private const val stanzaErrors = "urn:ietf:params:xml:ns:xmpp-stanzas"
private const val muc = "http://jabber.org/protocol/muc"
private const val mucUser = "$muc#user"
private const val mucOwner = "$muc#owner"
private const val mucConfig = "$muc#roomconfig"
private const val dataForm = "jabber:x:data"
private const val roomNamespace = "urn:basstok:xmpp:rooms:0"
internal const val XmppMaximumDevices = 8
internal const val XmppMaximumRoomDevices = 256
private const val archiveLimit = 8
private const val roomTrafficLimit = 64
private val digest = Regex("[a-f0-9]{64}")
private val nativeRoomNick = Regex("basstok-[a-f0-9]{32}")

internal fun isXmppArchiveId(id: String?) = id?.matches(digest) == true

internal data class XmppKey(val device: UInt, val prekey: Boolean, val ciphertext: String) {
    init {
        require(device != 0u)
        xmppBytes(ciphertext, 1, OmemoMaxKey)
    }
}

internal data class XmppEncrypted(val senderDevice: UInt, val initializationVector: String,
                                  val keys: List<XmppKey>, val ciphertext: String?) {
    init {
        require(senderDevice != 0u)
        require(xmppBytes(initializationVector, 12, 16).size in listOf(12, 16))
        require(keys.size in 1..XmppMaximumRoomDevices && keys.distinctBy(XmppKey::device).size == keys.size)
        ciphertext?.let { xmppBytes(it, 1, OmemoMaxBody) }
    }

    fun isRoomEnvelope(): Boolean = ciphertext != null && keys.none { it.device == senderDevice } &&
        keys.sumOf { it.ciphertext.length } + initializationVector.length + ciphertext.length <= 128 * 1024

    fun forDevice(device: Int): OmemoMessage? {
        val key = keys.singleOrNull { it.device == device.toUInt() } ?: return null
        return OmemoMessage(OmemoEnvelope(key.prekey, xmppBytes(key.ciphertext, 1, OmemoMaxKey)),
            xmppBytes(initializationVector, 12, 16), ciphertext?.let { xmppBytes(it, 1, OmemoMaxBody) } ?: ByteArray(0))
    }

    companion object {
        fun single(sender: Int, recipient: Int, message: OmemoMessage) = XmppEncrypted(
            sender.toUInt(), xmppBase64(message.iv()),
            listOf(XmppKey(recipient.toUInt(), message.envelope.prekey, xmppBase64(message.envelope.bytes()))),
            message.payload().takeIf { it.isNotEmpty() }?.let(::xmppBase64),
        )
    }
}

internal class XmppRemoteBundle(val identity: OmemoPublicKey, val signed: OmemoPreKey,
                                val signature: ByteArray, val prekeys: List<OmemoPreKey>) {
    fun initial(index: Int) = OmemoInitialKey(signed, signature, prekeys[index])
}

internal class XmppArchivedMessage(val id: String, val originId: String, val from: String,
                                   val at: Instant, val content: XmppEncrypted)

internal data class XmppArchivePage(val items: List<XmppArchivedMessage>, val continuation: String?)
internal class XmppPepUnavailable : Exception("Device information is unavailable")

internal class XmppWire(private val stream: XmppStream, private val me: String) {
    fun devices(jid: String): List<UInt> {
        val item = readPep(jid, deviceList) ?: return emptyList()
        val list = item.one(XmppOmemo, "list")
        xmppRequire(list.children.size <= XmppMaximumDevices)
        return list.children.map {
            xmppRequire(it.isName(XmppOmemo, "device"))
            it.number("id")
        }.also { xmppRequire(it.distinct().size == it.size) }
    }

    fun bundle(jid: String, device: UInt): XmppRemoteBundle? {
        val item = readPep(jid, "$bundlePrefix$device") ?: return null
        val bundle = item.one(XmppOmemo, "bundle")
        val signed = bundle.one(XmppOmemo, "signedPreKeyPublic")
        val prekeys = bundle.one(XmppOmemo, "prekeys").children
        xmppRequire(prekeys.size in 1..100)
        return XmppRemoteBundle(bundle.one(XmppOmemo, "identityKey").publicKey(),
            OmemoPreKey(signed.number("signedPreKeyId"), signed.publicKey()),
            xmppBytes(bundle.one(XmppOmemo, "signedPreKeySignature").text, 64, 64),
            prekeys.map {
                xmppRequire(it.isName(XmppOmemo, "preKeyPublic"))
                OmemoPreKey(it.number("preKeyId"), it.publicKey())
            }.also { xmppRequire(it.distinctBy(OmemoPreKey::id).size == it.size) },
        )
    }

    fun publish(bundle: OmemoBundle, existing: List<UInt>) {
        val id = bundle.device.toUInt()
        val local = existing.toSet() + id
        xmppRequire(local.size <= XmppMaximumDevices)
        val node = "$bundlePrefix$id"
        publishPep(node, bundleXml(bundle))
        if (id !in existing) {
            publishPep(deviceList, local.joinToString("", "<list xmlns='$XmppOmemo'>", "</list>") { "<device id='$it'/>" })
        }
        xmppRequire(id in devices(me))
        xmppRequire(bundle(me, id)?.identity == bundle.identity)
    }

    fun publishGuardedDevice(bundle: OmemoBundle, previous: XmppInstallationIdentity? = null) {
        val address = xmppXml(me)
        val discovery = stream.requestId()
        stream.send("<iq to='$address' type='get' id='$discovery'><query xmlns='$discoInfo'/></iq>")
        val features = stream.next().also { verifyIq(it, discovery, me) }
        xmppRequire(features.attribute("type") == "result" && features.one(discoInfo, "query")
            .all(discoInfo, "feature").count { it.attribute("var") == ownDevice } == 1)

        val id = stream.requestId()
        val expectation = previous?.let { " previous-device='${it.device}' previous-key='${xmppXml(it.identityKey)}'" }.orEmpty()
        stream.send("<iq to='$address' type='set' id='$id'>" +
            "<publish xmlns='$ownDevice' device='${bundle.device.toUInt()}'$expectation>${bundleXml(bundle)}</publish></iq>")
        val result = stream.next().also { verifyIq(it, id, me) }
        if (result.attribute("type") == "error" && result.one(XmppClient, "error").all(stanzaErrors, "conflict").size == 1)
            throw XmppDeviceUnavailable()
        xmppRequire(result.attribute("type") == "result" && result.children.isEmpty())
    }

    private fun bundleXml(bundle: OmemoBundle) = buildString {
        append("<bundle xmlns='$XmppOmemo'>")
        append("<signedPreKeyPublic signedPreKeyId='${bundle.signed.id}'>")
        append(xmppBase64(bundle.signed.key.bytes())).append("</signedPreKeyPublic>")
        append("<signedPreKeySignature>").append(xmppBase64(bundle.signature)).append("</signedPreKeySignature>")
        append("<identityKey>").append(xmppBase64(bundle.identity.bytes())).append("</identityKey><prekeys>")
        for (key in bundle.prekeys) {
            append("<preKeyPublic preKeyId='${key.id}'>").append(xmppBase64(key.key.bytes())).append("</preKeyPublic>")
        }
        append("</prekeys></bundle>")
    }

    private fun readPep(jid: String, node: String): XmppElement? {
        val id = stream.requestId()
        stream.send("<iq to='${xmppXml(jid)}' type='get' id='$id'><pubsub xmlns='$pubsub'><items node='$node'/></pubsub></iq>")
        val result = stream.next()
        verifyIq(result, id, jid)
        if (result.attribute("type") == "error") {
            val detail = result.one(XmppClient, "error")
            if (detail.all(stanzaErrors, "item-not-found").size != 1)
                throw XmppPepUnavailable()
            return null
        }
        val items = result.one(pubsub, "pubsub").one(pubsub, "items")
        xmppRequire(items.attribute("node") == node && items.children.size <= 1)
        return items.children.singleOrNull()?.also {
            xmppRequire(it.isName(pubsub, "item") && it.attribute("id") == "current")
        }
    }

    private fun publishPep(node: String, inner: String) {
        val id = stream.requestId()
        stream.send("<iq type='set' id='$id'><pubsub xmlns='$pubsub'><publish node='$node'>" +
            "<item id='current'>$inner</item></publish></pubsub></iq>")
        val result = stream.next()
        verifyIq(result, id, me)
        xmppRequire(result.attribute("type") == "result" &&
            result.one(pubsub, "pubsub").one(pubsub, "publish").attribute("node") == node)
    }

    fun send(peer: String, origin: String, encrypted: XmppEncrypted) {
        require(encrypted.keys.size <= 2 * XmppMaximumDevices)
        stream.send(encryptedMessage("chat", peer, origin, encrypted))
    }

    private fun encryptedMessage(type: String, to: String, origin: String, encrypted: XmppEncrypted,
                                 roomRevision: ULong? = null, devicesSha256: String? = null): String = buildString {
        val escaped = xmppXml(origin)
        append("<message type='$type' to='${xmppXml(to)}' id='$escaped'>")
        append("<origin-id xmlns='$stanzaIds' id='$escaped'/>")
        roomRevision?.let {
            append("<membership-revision xmlns='$roomNamespace' value='$it' devices-sha256='$devicesSha256'/>")
        }
        append("<encrypted xmlns='$XmppOmemo'><header sid='${encrypted.senderDevice}'>")
        for (key in encrypted.keys) {
            append("<key rid='${key.device}'")
            if (key.prekey) append(" prekey='true'")
            append(">${key.ciphertext}</key>")
        }
        append("<iv>${encrypted.initializationVector}</iv></header>")
        encrypted.ciphertext?.let { append("<payload>$it</payload>") }
        append("</encrypted></message>")
    }


    fun joinRoom(room: XmppRoom, host: String, nick: String) {
        require(me.substringAfter('@') == host)
        xmppRequire(!joinRoom(roomAddress(room, host), nick, requireOwner = false))
    }

    suspend fun createRoom(host: String, requestId: String, title: String, authorize: suspend () -> Unit): String {
        require(me.substringAfter('@') == host && UUID.fromString(requestId).toString() == requestId &&
            validXmppRoomTitle(title))
        val discovery = stream.requestId()
        authorize()
        stream.send("<iq type='get' to='$host' id='$discovery'><query xmlns='$discoInfo'/></iq>")
        val discovered = stream.next()
        verifyIq(discovered, discovery, host)
        xmppRequire(discovered.attribute("type") == "result")
        val info = discovered.one(discoInfo, "query")
        xmppRequire(info.all(discoInfo, "identity").any {
            it.attribute("category") == "conference" && it.attribute("type") == "text"
        } && info.all(discoInfo, "feature").any { it.attribute("var") == muc })

        val address = "b-$requestId@$host"
        val nick = "basstok-${UUID.randomUUID().toString().replace("-", "")}"
        authorize()
        val created = joinRoom(address, nick, requireOwner = true)
        authorize()
        val form = roomOwnerIq(address, "get").one(mucOwner, "query").one(dataForm, "x")
        fun value(variable: String): String {
            val field = form.all(dataForm, "field").singleOrNull { it.attribute("var") == variable }
                ?: throw XmppProtocolFailure()
            return field.one(dataForm, "value").text
        }
        val selectedTitle = value("muc#roomconfig_roomname")
        xmppRequire(form.attribute("type") == "form" && value("FORM_TYPE") == mucConfig &&
            value("muc#roomconfig_persistentroom") in listOf("1", "true") &&
            value("muc#roomconfig_membersonly") in listOf("1", "true") &&
            value("muc#roomconfig_publicroom") in listOf("0", "false") &&
            value("muc#roomconfig_whois") == "anyone")
        if (created) {
            val submit = "<x xmlns='$dataForm' type='submit'>" +
                "<field var='FORM_TYPE' type='hidden'><value>$mucConfig</value></field>" +
                "<field var='muc#roomconfig_roomname'><value>${xmppXml(title)}</value></field>" +
                "<field var='muc#roomconfig_persistentroom'><value>1</value></field>" +
                "<field var='muc#roomconfig_membersonly'><value>1</value></field>" +
                "<field var='muc#roomconfig_publicroom'><value>0</value></field>" +
                "<field var='muc#roomconfig_whois'><value>anyone</value></field></x>"
            authorize()
            roomOwnerIq(address, "set", submit)
        } else {
            xmppRequire(selectedTitle == title)
        }
        return address
    }

    private fun joinRoom(address: String, nick: String, requireOwner: Boolean): Boolean {
        require(nativeRoomNick.matches(nick))
        val occupant = "$address/$nick"
        stream.send("<presence to='${xmppXml(occupant)}'><x xmlns='$muc'><history maxstanzas='0'/></x></presence>")
        repeat(roomTrafficLimit) {
            val response = stream.next()
            if (response.isName(XmppClient, "presence") && response.attribute("from") == occupant) {
                val user = response.one(mucUser, "x")
                val status = user.all(mucUser, "status").map { it.attribute("code") }
                if ("110" in status) {
                    val item = user.one(mucUser, "item")
                    val affiliation = item.attribute("affiliation")
                    xmppRequire(response.attribute("to") == stream.boundAddress &&
                        response.attribute("type") == null && item.attribute("jid") == stream.boundAddress &&
                        (affiliation == "owner" || !requireOwner && affiliation == "member") && "321" !in status)
                    return "201" in status
                }
            }
            xmppRequire(roomTraffic(response, address))
        }
        throw XmppProtocolFailure()
    }

    private fun roomOwnerIq(address: String, type: String, form: String = ""): XmppElement {
        val id = stream.requestId()
        stream.send("<iq type='$type' to='$address' id='$id'><query xmlns='$mucOwner'>$form</query></iq>")
        repeat(roomTrafficLimit) {
            val response = stream.next()
            if (response.isName(XmppClient, "iq")) {
                verifyIq(response, id, address)
                xmppRequire(response.attribute("type") == "result" && response.attribute("to") == stream.boundAddress)
                return response
            }
            xmppRequire(roomTraffic(response, address))
        }
        throw XmppProtocolFailure()
    }

    fun sendRoom(room: XmppRoom, host: String, origin: String, revision: ULong, devicesSha256: String,
                 encrypted: XmppEncrypted) {
        require(revision > 0uL && encrypted.isRoomEnvelope() && me.substringAfter('@') == host &&
            UUID.fromString(origin).toString() == origin && isXmppArchiveId(devicesSha256))
        val address = roomAddress(room, host)
        stream.send(encryptedMessage("groupchat", address, origin, encrypted, revision, devicesSha256))
        // Wait for the server to process the selected stanza. Receipt
        // comparison still determines whether it committed.
        val id = stream.requestId()
        stream.send("<iq type='get' id='$id'><ping xmlns='urn:xmpp:ping'/></iq>")
        repeat(roomTrafficLimit) {
            val response = stream.next()
            if (response.isName(XmppClient, "iq")) {
                verifyIq(response, id, host)
                xmppRequire(response.attribute("type") == "result")
                return
            }
            xmppRequire(roomTraffic(response, address))
        }
        throw XmppProtocolFailure()
    }

    fun barrier(host: String, origin: String) {
        val id = stream.requestId()
        stream.send("<iq type='get' id='$id'><ping xmlns='urn:xmpp:ping'/></iq>")
        val reply = stream.next()
        if (reply.isName(XmppClient, "message") && reply.attribute("id") == origin &&
            reply.attribute("type") == "error") throw XmppProtocolFailure()
        verifyIq(reply, id, host)
        xmppRequire(reply.attribute("type") == "result")
    }

    fun readArchive(peer: String, before: String? = null, after: String? = null): XmppArchivePage {
        return archivePage(me, peer, before, after)
    }

    fun readRoomArchive(room: XmppRoom, host: String, before: String? = null,
                        after: String? = null, fromBeginning: Boolean = false): XmppArchivePage {
        require(me.substringAfter('@') == host && (!fromBeginning || before == null && after == null))
        return archivePage(roomAddress(room, host), null, before, after, fromBeginning)
    }

    private fun roomAddress(room: XmppRoom, host: String) =
        requireNotNull(room.jid).also { require(room.joined && room.locator.admitsJid(it, host)) }

    private fun archivePage(address: String, peer: String?, before: String?, after: String?,
                            fromBeginning: Boolean = false): XmppArchivePage {
        require(before == null || after == null)
        val cursor = after ?: before
        require(cursor == null || isXmppArchiveId(cursor))
        val backward = after == null && !fromBeginning
        val range = when {
            fromBeginning -> ""
            backward -> "<before>${cursor.orEmpty()}</before>"
            else -> "<after>$after</after>"
        }
        val id = stream.requestId()
        val withPeer = peer?.let { "<field var='with'><value>${xmppXml(it)}</value></field>" }.orEmpty()
        stream.send("<iq type='set' to='${xmppXml(address)}' id='$id'><query xmlns='$archive' queryid='$id'>" +
            "<x xmlns='jabber:x:data' type='submit'><field var='FORM_TYPE' type='hidden'><value>$archive</value></field>" +
            "$withPeer</x>" +
            "<set xmlns='$rsm'><max>$archiveLimit</max>$range</set></query></iq>")
        val items = mutableListOf<XmppArchivedMessage>()
        repeat(if (peer == null) roomTrafficLimit else archiveLimit + 1) {
            val stanza = stream.next()
            if (stanza.isName(XmppClient, "iq")) {
                verifyIq(stanza, id, address)
                xmppRequire(stanza.attribute("type") == "result")
                val fin = stanza.one(archive, "fin")
                val complete = fin.attribute("complete")
                val boundary = if (backward) "first" else "last"
                val ranges = fin.one(rsm, "set")
                val marker = ranges.all(rsm, boundary).singleOrNull()?.text
                if (peer == null) {
                    xmppRequire(complete in listOf("true", "false") &&
                        ranges.all(rsm, "first").singleOrNull()?.text == items.firstOrNull()?.id &&
                        ranges.all(rsm, "last").singleOrNull()?.text == items.lastOrNull()?.id)
                }
                xmppRequire(complete == "true" ||
                    (complete == "false" && isXmppArchiveId(marker) && marker != cursor &&
                        (backward || marker == items.lastOrNull()?.id)))
                return XmppArchivePage(items, if (complete == "true") null else marker)
            }
            if (peer == null && stanza.all(archive, "result").isEmpty()) {
                xmppRequire(roomTraffic(stanza, address))
                return@repeat
            }
            xmppRequire(items.size < archiveLimit)
            val archived = readArchived(stanza, id, address, peer)
            xmppRequire(items.none { it.id == archived.id })
            items += archived
        }
        throw XmppProtocolFailure()
    }

    private fun roomTraffic(stanza: XmppElement, room: String): Boolean {
        val from = stanza.attribute("from").orEmpty()
        if (!from.startsWith("$room/") || from.length == room.length + 1 ||
            stanza.attribute("to") != stream.boundAddress) return false
        if (stanza.isName(XmppClient, "message")) return stanza.attribute("type") == "groupchat"
        return stanza.isName(XmppClient, "presence") && stanza.attribute("type") != "error" &&
            stanza.one(mucUser, "x").all(mucUser, "status").none {
                it.attribute("code") in listOf("110", "321")
            }
    }

    private fun readArchived(stanza: XmppElement, query: String, address: String, peer: String?): XmppArchivedMessage {
        xmppRequire(stanza.isName(XmppClient, "message") && stanza.attribute("from") == address)
        val result = stanza.one(archive, "result")
        val id = result.attribute("id")
        xmppRequire(isXmppArchiveId(id) && result.attribute("queryid") == query)
        val copy = result.one(forwarded, "forwarded")
        val at = Instant.parse(copy.one("urn:xmpp:delay", "delay").attribute("stamp"))
        val original = copy.one(XmppClient, "message")
        val from = original.attribute("from").orEmpty()
        val destination = original.attribute("to")
        xmppRequire(original.all(XmppClient, "body").isEmpty())
        val source = if (peer == null) {
            xmppRequire(original.attribute("type") == "groupchat" && from.startsWith("$address/") &&
                from.length > address.length + 1 && destination == stream.boundAddress)
            val sender = original.one(mucUser, "x").one(mucUser, "item").attribute("jid").orEmpty()
            xmppRequire(validHostedXmppJid(sender) && sender.substringAfter('@') == me.substringAfter('@'))
            sender
        } else {
            xmppRequire(original.attribute("type") == "chat" &&
                ((from == peer && destination == me) || (from == me && destination == peer)))
            from
        }
        val archiveId = original.one(stanzaIds, "stanza-id")
        val origin = original.one(stanzaIds, "origin-id").attribute("id").orEmpty()
        xmppRequire(archiveId.attribute("by") == address && archiveId.attribute("id") == id &&
            origin == original.attribute("id") && origin.length in 1..128 && origin.all { it in '!'..'~' })
        val encrypted = original.one(XmppOmemo, "encrypted")
        val header = encrypted.one(XmppOmemo, "header")
        val payloads = encrypted.all(XmppOmemo, "payload")
        xmppRequire(payloads.size <= 1)
        val keys = header.all(XmppOmemo, "key").map {
            val prekey = it.attribute("prekey")
            xmppRequire(prekey in listOf(null, "true", "1", "false", "0"))
            XmppKey(it.number("rid"), prekey == "true" || prekey == "1", it.text)
        }
        val content = XmppEncrypted(header.number("sid"), header.one(XmppOmemo, "iv").text, keys,
            payloads.singleOrNull()?.text)
        xmppRequire(if (peer == null) content.isRoomEnvelope() else keys.size <= 2 * XmppMaximumDevices)
        return XmppArchivedMessage(checkNotNull(id), origin, source, at, content)
    }

    private fun verifyIq(stanza: XmppElement, id: String, owner: String) {
        xmppRequire(stanza.isName(XmppClient, "iq") && stanza.attribute("id") == id &&
            stanza.attribute("from") == owner && stanza.attribute("type") in listOf("result", "error"))
    }
}

private fun XmppElement.number(name: String): UInt {
    val raw = attribute(name)
    val number = raw?.toUIntOrNull() ?: throw XmppProtocolFailure()
    xmppRequire(number > 0u && raw == number.toString())
    return number
}

private fun XmppElement.publicKey() = OmemoPublicKey(xmppBytes(text, OmemoPublicKeySize, OmemoPublicKeySize))
