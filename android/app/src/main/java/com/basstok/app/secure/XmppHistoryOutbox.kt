package com.basstok.app.secure

import java.nio.ByteBuffer

internal data class XmppHistoryBatch(val through: Long, val rows: List<XmppHistoryText>)

internal const val XmppHistoryOutboxPrefix = "recovery-pending/"
internal const val XmppHistoryOutboxEnd = "recovery-pending0"

internal fun xmppHistoryOutboxKey(sequence: Long): String =
    XmppHistoryOutboxPrefix + sequence.toString().padStart(19, '0')

/** Authenticated text is indexed inside its existing device/body transaction. */
internal fun retainKnownHistory(rows: OmemoStorage.Rows, coordinate: XmppHistoryCoordinate, body: ByteArray) {
    val text = body.omemoText()?.takeIf(String::isNotEmpty) ?: return
    val entry = XmppHistoryText(coordinate, text)
    val proof = entry.encodeStored()
    try {
        val index = "recovery-proof/${coordinate.archiveId}"
        val digest = knownHistoryDigest(proof).encodeToByteArray()
        val previous = rows.read(index)
        if (previous != null) {
            check(previous.contentEquals(digest))
            return
        }
        val sequence = rows.read("recovery-sequence")?.let(::readHistorySequence) ?: 0
        check(sequence < Long.MAX_VALUE)
        val next = sequence + 1
        rows.write(xmppHistoryOutboxKey(next), proof)
        rows.write(index, digest)
        rows.write("recovery-sequence", ByteBuffer.allocate(Long.SIZE_BYTES).putLong(next).array())
    } finally {
        proof.fill(0)
    }
}

internal fun readKnownHistoryBatch(rows: OmemoStorage.Rows, after: Long?): XmppHistoryBatch? {
    val batch = mutableListOf<XmppHistoryText>()
    var size = 0
    var sequence = after
    while (true) {
        val scope = rows.recoveryOutbox(sequence) ?: break
        val row = rows.readHistoryText(scope)
        val rowSize = row.encodedSize()
        if (knownHistoryPlaintextSize(batch.size + 1, size + rowSize) > XmppHistoryClearLimit) {
            check(batch.isNotEmpty())
            break
        }
        val id = scope.removePrefix(XmppHistoryOutboxPrefix).toLong()
        check(id > (sequence ?: 0))
        batch += row
        size += rowSize
        sequence = id
    }
    return if (batch.isEmpty()) null else XmppHistoryBatch(checkNotNull(sequence), batch)
}

internal fun OmemoStorage.Rows.readHistoryText(scope: String): XmppHistoryText {
    val encoded = checkNotNull(read(scope))
    return try { readStoredHistory(encoded) } finally { encoded.fill(0) }
}

private fun readHistorySequence(bytes: ByteArray): Long =
    ByteBuffer.wrap(bytes).long.also { check(bytes.size == Long.SIZE_BYTES && it > 0) }
