package com.basstok.app.secure

import com.basstok.app.api.XmppInstallationIdentity
import java.time.Instant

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
internal const val XmppMaximumDevices = 8
private const val archiveLimit = 8
private val digest = Regex("[a-f0-9]{64}")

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
        require(keys.size in 1..2 * XmppMaximumDevices && keys.distinctBy(XmppKey::device).size == keys.size)
        ciphertext?.let { xmppBytes(it, 1, OmemoMaxBody) }
    }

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
        stream.send(buildString {
            val escaped = xmppXml(origin)
            append("<message type='chat' to='${xmppXml(peer)}' id='$escaped'>")
            append("<origin-id xmlns='$stanzaIds' id='$escaped'/>")
            append("<encrypted xmlns='$XmppOmemo'><header sid='${encrypted.senderDevice}'>")
            for (key in encrypted.keys) {
                append("<key rid='${key.device}'")
                if (key.prekey) append(" prekey='true'")
                append(">${key.ciphertext}</key>")
            }
            append("<iv>${encrypted.initializationVector}</iv></header>")
            encrypted.ciphertext?.let { append("<payload>$it</payload>") }
            append("</encrypted></message>")
        })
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
        require(before == null || after == null)
        val cursor = after ?: before
        require(cursor == null || isXmppArchiveId(cursor))
        val direction = if (after == null) "before" else "after"
        val id = stream.requestId()
        stream.send("<iq type='set' to='${xmppXml(me)}' id='$id'><query xmlns='$archive' queryid='$id'>" +
            "<x xmlns='jabber:x:data' type='submit'><field var='FORM_TYPE' type='hidden'><value>$archive</value></field>" +
            "<field var='with'><value>${xmppXml(peer)}</value></field></x>" +
            "<set xmlns='$rsm'><max>$archiveLimit</max><$direction>${cursor.orEmpty()}</$direction></set></query></iq>")
        val items = mutableListOf<XmppArchivedMessage>()
        while (true) {
            val stanza = stream.next()
            if (stanza.isName(XmppClient, "iq")) {
                verifyIq(stanza, id, me)
                xmppRequire(stanza.attribute("type") == "result")
                val fin = stanza.one(archive, "fin")
                val complete = fin.attribute("complete")
                val boundary = if (after == null) "first" else "last"
                val marker = fin.one(rsm, "set").all(rsm, boundary).singleOrNull()?.text
                xmppRequire(complete == "true" ||
                    (complete == "false" && isXmppArchiveId(marker) && marker != cursor &&
                        (after == null || marker == items.lastOrNull()?.id)))
                return XmppArchivePage(items, if (complete == "true") null else marker)
            }
            xmppRequire(items.size < archiveLimit)
            val archived = readArchived(stanza, id, peer)
            xmppRequire(items.none { it.id == archived.id })
            items += archived
        }
    }

    private fun readArchived(stanza: XmppElement, query: String, peer: String): XmppArchivedMessage {
        xmppRequire(stanza.isName(XmppClient, "message") && stanza.attribute("from") == me)
        val result = stanza.one(archive, "result")
        val id = result.attribute("id")
        xmppRequire(isXmppArchiveId(id) && result.attribute("queryid") == query)
        val copy = result.one(forwarded, "forwarded")
        val at = Instant.parse(copy.one("urn:xmpp:delay", "delay").attribute("stamp"))
        val original = copy.one(XmppClient, "message")
        val source = original.attribute("from")
        val destination = original.attribute("to")
        xmppRequire(original.attribute("type") == "chat" &&
            ((source == peer && destination == me) || (source == me && destination == peer)) &&
            original.all(XmppClient, "body").isEmpty())
        val archiveId = original.one(stanzaIds, "stanza-id")
        val origin = original.one(stanzaIds, "origin-id").attribute("id").orEmpty()
        xmppRequire(archiveId.attribute("by") == me && archiveId.attribute("id") == id &&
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
        return XmppArchivedMessage(checkNotNull(id), origin, checkNotNull(source), at,
            XmppEncrypted(header.number("sid"), header.one(XmppOmemo, "iv").text, keys, payloads.singleOrNull()?.text))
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
