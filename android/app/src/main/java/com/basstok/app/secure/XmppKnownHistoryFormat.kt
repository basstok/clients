package com.basstok.app.secure

import com.basstok.app.api.validHostedXmppJid
import com.basstok.app.model.MemberIdentity
import com.basstok.app.model.communicationReference
import com.basstok.app.model.validCommunicationReference
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.security.SecureRandom
import java.time.Instant
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal const val XmppHistorySealedLimit = 66 * 1024
private const val NonceBytes = 12
private const val TagBytes = 16
internal const val XmppHistoryClearLimit = XmppHistorySealedLimit - NonceBytes - TagBytes
private const val KeyBytes = 32
private const val MinimumRowBytes = 223 // Three 67-byte digest fields and the smallest six remaining fields.
internal const val XmppHistoryLastTimestamp = 253_402_300_799_999L
private const val AadDomain = "Basstok known history recovery v1"
private val historyRandom = SecureRandom()

internal data class XmppHistoryOwner(val member: MemberIdentity, val jid: String) {
    init {
        require(validHostedXmppJid(jid) && member.validHistoryIdentity())
    }
}

internal data class XmppHistoryPosition(
    val epoch: String,
    val keyId: String,
    val ordinal: ULong,
    val previous: String?,
    val requestId: String,
) {
    init {
        require(isHistoryToken(epoch) && isHistoryToken(keyId) && isHistoryToken(requestId) && ordinal > 0uL)
        require(if (ordinal == 1uL) previous == null else isXmppArchiveId(previous))
    }

    fun additionalData(owner: XmppHistoryOwner): ByteArray = historyFields(AadDomain, listOf(
        owner.member.accountId, owner.member.memberId, owner.jid, epoch, keyId, ordinal.toString(),
        previous.orEmpty(), requestId,
    ))
}

internal data class XmppHistoryCoordinate(
    val conversationId: String,
    val archiveId: String,
    val mine: Boolean,
    val sender: MemberIdentity,
    val timestampMillis: Long,
    val envelopeDigest: String,
) {
    init {
        require(isXmppArchiveId(conversationId) && isXmppArchiveId(archiveId) && isXmppArchiveId(envelopeDigest))
        require(sender.validHistoryIdentity() && timestampMillis in 1..XmppHistoryLastTimestamp)
    }

    fun fields(): List<String> = listOf(
        conversationId, archiveId, if (mine) "outgoing" else "incoming", sender.accountId, sender.memberId,
        timestampMillis.toString(), envelopeDigest,
    )

    fun belongsTo(owner: XmppHistoryOwner): Boolean =
        if (mine) sender == owner.member else sender.accountId != owner.member.accountId

    companion object {
        fun read(input: HistoryFields): XmppHistoryCoordinate {
            val conversation = input.field()
            val archive = input.field()
            val direction = input.field()
            require(direction == "incoming" || direction == "outgoing")
            val member = MemberIdentity(input.field(), input.field())
            val stamp = input.field()
            val millis = stamp.toLongOrNull()
            require(millis != null && millis.toString() == stamp)
            return XmppHistoryCoordinate(conversation, archive, direction == "outgoing", member, millis, input.field())
        }
    }
}

internal class XmppHistoryText(val coordinate: XmppHistoryCoordinate, val body: String) {
    init {
        val bytes = body.encodeToByteArray(throwOnInvalidSequence = true)
        try { require(bytes.size in 1..OmemoMaxBody) } finally { bytes.fill(0) }
    }

    fun fields(): List<String> = coordinate.fields() + body
}

internal fun isHistoryToken(value: String?): Boolean = value != null && historyHex(value, 32)

private fun MemberIdentity.validHistoryIdentity(): Boolean =
    communicationReference.matches(accountId) && validCommunicationReference(memberId)

private fun historyHex(value: String, length: Int): Boolean =
    value.length == length && value.all { it in '0'..'9' || it in 'a'..'f' }

internal fun historyUnsigned(value: String): ULong =
    requireNotNull(value.toULongOrNull()).also { require(it.toString() == value) }

internal fun newHistoryToken(): String = ByteArray(16).also(historyRandom::nextBytes).historyHex()

internal fun newHistoryKey(): ByteArray = ByteArray(KeyBytes).also(historyRandom::nextBytes)

internal fun historyKeyCode(key: ByteArray): String {
    require(key.size == KeyBytes)
    return xmppBase64(key)
}

internal fun historyKeyFromCode(code: String): ByteArray = xmppBytes(code.trim(), KeyBytes, KeyBytes)

internal fun historyFields(domain: String, fields: List<String>): ByteArray =
    ByteArrayOutputStream().use { output ->
        output.write(domain.encodeToByteArray(throwOnInvalidSequence = true))
        fields.forEach { value ->
            val bytes = value.encodeToByteArray(throwOnInvalidSequence = true)
            try {
                output.write(bytes.size.toString().encodeToByteArray())
                output.write(':'.code)
                output.write(bytes)
            } finally {
                bytes.fill(0)
            }
        }
        output.toByteArray()
    }

internal class HistoryFields(private val bytes: ByteArray) {
    private var index = 0

    fun field(): String {
        val start = index
        while (index < bytes.size && index - start < 6 && bytes[index].toInt() in '0'.code..'9'.code) index++
        require(index > start && index < bytes.size && bytes[index] == ':'.code.toByte())
        val length = bytes.decodeToString(start, index++).toInt()
        require(length.toString().length == index - start - 1 && length <= bytes.size - index)
        val end = index + length
        return bytes.decodeToString(index, end, throwOnInvalidSequence = true).also { index = end }
    }

    fun done() = require(index == bytes.size)
}

internal fun knownHistoryPlaintext(rows: List<XmppHistoryText>): ByteArray {
    require(rows.isNotEmpty() && rows.size <= XmppHistoryClearLimit / MinimumRowBytes)
    require(rows.sumOf { it.encodedSize() } + fieldSize(rows.size.toString()) <= XmppHistoryClearLimit)
    return historyFields("", listOf(rows.size.toString()) + rows.flatMap(XmppHistoryText::fields))
}

internal fun XmppHistoryText.encodedSize(): Int = fields().sumOf(::fieldSize)

internal fun knownHistoryPlaintextSize(count: Int, rowsSize: Int): Int = fieldSize(count.toString()) + rowsSize

private fun fieldSize(value: String): Int {
    val bytes = value.encodeToByteArray(throwOnInvalidSequence = true)
    return try { bytes.size + bytes.size.toString().length + 1 } finally { bytes.fill(0) }
}

internal fun XmppHistoryText.encodeStored(): ByteArray = historyFields("", fields())

internal fun readStoredHistory(bytes: ByteArray): XmppHistoryText = HistoryFields(bytes).let { input ->
    XmppHistoryText(XmppHistoryCoordinate.read(input), input.field()).also { input.done() }
}

private fun readKnownHistoryPlaintext(bytes: ByteArray, owner: XmppHistoryOwner): List<XmppHistoryText> {
    require(bytes.size in 1..XmppHistoryClearLimit)
    val input = HistoryFields(bytes)
    val count = historyUnsigned(input.field())
    require(count in 1uL..(bytes.size / MinimumRowBytes).toULong())
    return List(count.toInt()) {
        val coordinate = XmppHistoryCoordinate.read(input)
        require(coordinate.belongsTo(owner))
        XmppHistoryText(coordinate, input.field())
    }.also { rows ->
        input.done()
        require(rows.map { it.coordinate.archiveId }.distinct().size == rows.size)
    }
}

internal fun sealKnownHistory(
    owner: XmppHistoryOwner,
    position: XmppHistoryPosition,
    rows: List<XmppHistoryText>,
    key: ByteArray,
    nonce: ByteArray = ByteArray(NonceBytes).also(historyRandom::nextBytes),
): ByteArray {
    require(key.size == KeyBytes && nonce.size == NonceBytes)
    require(rows.all { it.coordinate.belongsTo(owner) } &&
        rows.map { it.coordinate.archiveId }.distinct().size == rows.size)
    val plain = knownHistoryPlaintext(rows)
    return try {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(8 * TagBytes, nonce))
        cipher.updateAAD(position.additionalData(owner))
        nonce + cipher.doFinal(plain)
    } finally {
        plain.fill(0)
    }
}

internal fun openKnownHistory(owner: XmppHistoryOwner, position: XmppHistoryPosition,
                              sealed: ByteArray, key: ByteArray): List<XmppHistoryText> {
    require(key.size == KeyBytes && sealed.size in NonceBytes + TagBytes + 1..XmppHistorySealedLimit)
    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
    cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(8 * TagBytes, sealed, 0, NonceBytes))
    cipher.updateAAD(position.additionalData(owner))
    val clear = cipher.doFinal(sealed, NonceBytes, sealed.size - NonceBytes)
    return try { readKnownHistoryPlaintext(clear, owner) } finally { clear.fill(0) }
}

internal fun knownHistoryBase64(sealed: ByteArray): String = Base64.getEncoder().encodeToString(sealed)

internal fun knownHistorySealed(value: String): ByteArray {
    require(value.length in 40..4 * ((XmppHistorySealedLimit + 2) / 3))
    val bytes = Base64.getDecoder().decode(value)
    require(bytes.size in NonceBytes + TagBytes + 1..XmppHistorySealedLimit && knownHistoryBase64(bytes) == value)
    return bytes
}

internal fun knownHistoryDigest(sealed: ByteArray): String =
    MessageDigest.getInstance("SHA-256").digest(sealed).historyHex()

private fun ByteArray.historyHex(): String {
    val digits = "0123456789abcdef"
    return buildString(2 * size) {
        for (byte in this@historyHex) {
            val bits = byte.toInt() and 0xff
            append(digits[bits shr 4])
            append(digits[bits and 15])
        }
    }
}

private fun historyFieldDigest(domain: String, fields: List<String>): String =
    knownHistoryDigest(historyFields(domain, fields))

internal fun XmppEncrypted.knownHistoryEnvelope(archive: String): String {
    require(isXmppArchiveId(archive))
    val keyDigests = keys.map { key ->
        historyFieldDigest("Basstok XMPP device ciphertext v1",
            listOf(key.device.toString(), key.prekey.toString(), key.ciphertext))
    }
    return historyFieldDigest("Basstok XMPP encrypted submission v1",
        listOf(archive, senderDevice.toString(), initializationVector, ciphertext.orEmpty()) + keyDigests)
}

internal fun knownHistoryCoordinate(owner: XmppHistoryOwner, participant: XmppHistoryOwner,
                                    archived: XmppArchivedMessage): XmppHistoryCoordinate {
    require(archived.from == owner.jid || archived.from == participant.jid)
    val mine = archived.from == owner.jid
    return knownHistoryCoordinate(knownHistoryConversation(owner, participant), owner, participant, archived.id, archived.originId,
        mine, archived.at.toEpochMilli(), archived.content)
}

internal fun knownOutgoingHistoryCoordinate(owner: XmppHistoryOwner, participant: XmppHistoryOwner,
                                            id: String, origin: String, recordedAtMillis: Long,
                                            content: XmppEncrypted): XmppHistoryCoordinate =
    knownHistoryCoordinate(knownHistoryConversation(owner, participant), owner, participant, id,
        origin, true, recordedAtMillis, content)

private fun knownHistoryConversation(owner: XmppHistoryOwner, participant: XmppHistoryOwner): String {
    require(owner.member.accountId != participant.member.accountId && owner.jid != participant.jid &&
        owner.jid.substringAfter('@') == participant.jid.substringAfter('@'))
    val pair = listOf(owner.jid.substringBefore('@'), participant.jid.substringBefore('@')).sorted()
    return historyFieldDigest("Basstok hosted XMPP conversation v1", pair)
}

private fun knownHistoryCoordinate(conversation: String, owner: XmppHistoryOwner, participant: XmppHistoryOwner,
                                   id: String, origin: String, mine: Boolean, recordedAtMillis: Long,
                                   content: XmppEncrypted): XmppHistoryCoordinate {
    require(content.ciphertext != null)
    val sender = if (mine) owner.member else participant.member
    val expected = historyFieldDigest("Basstok XMPP direct stanza v1",
        listOf(conversation, sender.accountId, sender.memberId, origin))
    require(expected == id)
    return XmppHistoryCoordinate(conversation, expected, mine, sender, recordedAtMillis,
        content.knownHistoryEnvelope(expected))
}
