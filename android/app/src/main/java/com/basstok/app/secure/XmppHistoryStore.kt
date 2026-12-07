package com.basstok.app.secure

import android.content.Context
import java.io.File
import java.nio.ByteBuffer

internal data class XmppHistoryContinuation(val id: String, val ordinal: ULong, val cursor: String)

internal data class XmppHistoryProgress(val head: String, val next: XmppHistoryContinuation?)

internal class XmppHistoryKey(val epoch: String, val id: String, val bytes: ByteArray)

internal class XmppHistoryAutomaticBackup(val revision: ULong?) {
    val enabled get() = revision != null
}

internal class XmppPendingHistory(val revision: ULong, val position: XmppHistoryPosition,
                                  val device: String, val through: Long, val sealed: ByteArray)

internal data class XmppHistoryClear(val revision: ULong, val epoch: String, val keyId: String,
                                     val head: String, val requestId: String) {
    init {
        require(revision > 0uL && revision < ULong.MAX_VALUE && isHistoryToken(epoch) && isHistoryToken(keyId) &&
            isXmppArchiveId(head) && isHistoryToken(requestId))
    }
}

/** Keystore-sealed history shared only by this exact HTTPS owner and hosted generation. */
internal class XmppHistoryStore(context: Context, origin: String, private val owner: XmppHistoryOwner) {
    private val scope = "recovery-${omemoScopeKey(*omemoOwnerScope(origin, owner.member, owner.jid))}"
    private val storage = OmemoStorage(File(context.applicationContext.noBackupFilesDir, "omemo-$scope"), scope)

    fun body(coordinate: XmppHistoryCoordinate): String? =
        read { rows ->
            val data = rows.read("body/${coordinate.archiveId}") ?: return@read null
            try {
                val value = readStoredHistory(data)
                check(value.coordinate == coordinate) { "Saved text does not match its authenticated archive receipt" }
                value.body
            } finally { data.fill(0) }
        }

    fun key(): XmppHistoryKey? = read { rows -> rows.historyKey() }

    fun pendingKey(): XmppHistoryKey? = read { rows -> rows.historyKey("pending-key") ?: rows.historyKey() }

    fun restored(): XmppHistoryProgress? = read { rows -> rows.progress("restore") }

    fun restoredPrefix(epoch: String, id: String): String? = read { rows ->
        val prefix = rows.read("restore-prefix")?.decodeToString() ?: return@read null
        check(prefix.length == 128 && isXmppArchiveId(prefix.substring(64)))
        prefix.substring(64).takeIf { prefix.startsWith(epoch + id) }
    }

    fun automaticBackup(): XmppHistoryAutomaticBackup? = read { rows ->
        rows.read("automatic")?.let { encoded ->
            val selectedRevision = when {
                encoded.size == 1 && encoded[0] == 0.toByte() -> null
                // The previous flag can start the first backup only before any selection has changed.
                encoded.size == 1 && encoded[0] == 1.toByte() -> 0uL
                encoded.size == Long.SIZE_BYTES -> ByteBuffer.wrap(encoded).long.toULong()
                else -> error("Invalid Messages automatic backup choice")
            }
            XmppHistoryAutomaticBackup(selectedRevision)
        }
    }

    fun setAutomaticBackup(selectedRevision: ULong?) = edit { rows ->
        val encoded = if (selectedRevision == null) byteArrayOf(0)
        else ByteBuffer.allocate(Long.SIZE_BYTES).putLong(selectedRevision.toLong()).array()
        rows.write("automatic", encoded)
    }

    fun pendingClear(): XmppHistoryClear? = read { it.pendingClear() }

    fun stageClear(clear: XmppHistoryClear) = edit { rows ->
        rows.write("automatic", byteArrayOf(0))
        rows.write("clear", historyFields("", listOf(clear.revision.toString(), clear.epoch, clear.keyId,
            clear.head, clear.requestId)))
    }

    fun finishClear(clear: XmppHistoryClear, providerConfirmed: Boolean) = edit { rows ->
        check(rows.pendingClear() == clear)
        val key = rows.historyKey()
        try {
            if (key?.epoch == clear.epoch && key.id == clear.keyId) {
                rows.remove("key")
                rows.remove("restore")
                rows.remove("restore-prefix")
            }
        } finally { key?.bytes?.fill(0) }
        if (providerConfirmed) rows.remove("clear")
    }

    fun import(progress: XmppHistoryProgress, messages: List<XmppHistoryText>, key: XmppHistoryKey) =
        edit { rows ->
            for (message in messages) {
                require(message.coordinate.belongsTo(owner))
                val body = "body/${message.coordinate.archiveId}"
                val existing = rows.read(body)
                val encoded = message.encodeStored()
                try {
                    if (existing == null) rows.write(body, encoded)
                    else require(existing.contentEquals(encoded)) { "Conflicting archive text in selected recovery" }
                } finally {
                    existing?.fill(0)
                    encoded.fill(0)
                }
            }
            rows.saveHistoryKey(key)
            rows.writeProgress("restore", progress)
            if (progress.next == null) rows.write("restore-prefix", (key.epoch + key.id + progress.head).encodeToByteArray())
        }

    fun backedUpThrough(device: String, epoch: String): Long? = read { rows ->
        rows.read(checkpoint(device, epoch))?.let { encoded ->
            check(encoded.size == Long.SIZE_BYTES)
            ByteBuffer.wrap(encoded).long.also { check(it > 0) }
        }
    }

    fun statusForPending(): XmppPendingHistory? = read { rows -> rows.pendingHistory() }

    fun pendingProgress(): XmppHistoryProgress? = read { rows -> rows.progress("pending-scan") }

    fun advancePending(progress: XmppHistoryProgress) = edit { rows -> rows.writeProgress("pending-scan", progress) }

    fun stage(pending: XmppPendingHistory, key: XmppHistoryKey) = edit { rows ->
        check(rows.read("pending") == null)
        check(isXmppArchiveId(pending.device) && pending.through > 0)
        val position = pending.position
        check(key.epoch == position.epoch && key.id == position.keyId)
        val bytes = historyFields("", listOf(pending.revision.toString(), position.epoch, position.keyId,
            position.ordinal.toString(), position.previous.orEmpty(), position.requestId, pending.device,
            pending.through.toString(), knownHistoryBase64(pending.sealed)))
        rows.saveHistoryKey(key, scope = "pending-key")
        rows.write("pending", bytes)
    }

    fun finish(pending: XmppPendingHistory, committed: Boolean) = edit { rows ->
        val single = checkNotNull(rows.pendingHistory())
        check(single.position == pending.position && single.revision == pending.revision &&
            single.device == pending.device && single.through == pending.through &&
            single.sealed.contentEquals(pending.sealed))
        if (committed) {
            val key = checkNotNull(rows.historyKey("pending-key") ?: rows.historyKey())
            try {
                check(key.epoch == pending.position.epoch && key.id == pending.position.keyId)
                rows.saveHistoryKey(key)
            } finally { key.bytes.fill(0) }
            val cursor = checkpoint(pending.device, pending.position.epoch)
            val before = rows.read(cursor)?.let { ByteBuffer.wrap(it).long } ?: 0
            check(pending.through > before)
            rows.write(cursor, ByteBuffer.allocate(Long.SIZE_BYTES).putLong(pending.through).array())
        }
        rows.remove("pending")
        rows.remove("pending-key")
        rows.remove("pending-scan")
    }

    private fun checkpoint(device: String, epoch: String): String {
        require(isXmppArchiveId(device) && isHistoryToken(epoch))
        return "uploaded/$epoch/$device"
    }

    private fun OmemoStorage.Rows.pendingHistory(): XmppPendingHistory? {
        val data = read("pending") ?: return null
        val input = HistoryFields(data)
        val revision = historyUnsigned(input.field())
        val position = XmppHistoryPosition(input.field(), input.field(), historyUnsigned(input.field()),
            input.field().ifEmpty { null }, input.field())
        val login = input.field()
        val through = input.field().toLong()
        require(isXmppArchiveId(login) && through > 0)
        val sealed = knownHistorySealed(input.field())
        input.done()
        return XmppPendingHistory(revision, position, login, through, sealed)
    }

    private fun OmemoStorage.Rows.pendingClear(): XmppHistoryClear? {
        val data = read("clear") ?: return null
        val input = HistoryFields(data)
        val clear = XmppHistoryClear(historyUnsigned(input.field()), input.field(), input.field(), input.field(), input.field())
        input.done()
        return clear
    }

    private fun OmemoStorage.Rows.progress(scope: String): XmppHistoryProgress? {
        val data = read(scope) ?: return null
        val input = HistoryFields(data)
        val head = input.field()
        val id = input.field()
        val ordinal = input.field()
        val cursor = input.field()
        input.done()
        require(isXmppArchiveId(head))
        val next = if (id.isEmpty()) {
            require(ordinal.isEmpty() && cursor.isEmpty())
            null
        } else {
            require(isXmppArchiveId(id) && com.basstok.app.api.validHistoryCursor(cursor))
            XmppHistoryContinuation(id, historyUnsigned(ordinal).also { require(it > 0uL) }, cursor)
        }
        return XmppHistoryProgress(head, next)
    }

    private fun OmemoStorage.Rows.writeProgress(scope: String, progress: XmppHistoryProgress) {
        val next = progress.next
        write(scope, historyFields("", listOf(progress.head, next?.id.orEmpty(), next?.ordinal?.toString().orEmpty(),
            next?.cursor.orEmpty())))
    }

    private fun OmemoStorage.Rows.historyKey(scope: String = "key"): XmppHistoryKey? {
        val data = read(scope) ?: return null
        try {
            check(data.size == 96)
            val epoch = data.decodeToString(0, 32)
            val id = data.decodeToString(32, 64)
            check(isHistoryToken(epoch) && isHistoryToken(id))
            return XmppHistoryKey(epoch, id, data.copyOfRange(64, 96))
        } finally { data.fill(0) }
    }

    private fun OmemoStorage.Rows.saveHistoryKey(key: XmppHistoryKey, scope: String = "key") {
        require(isHistoryToken(key.epoch) && isHistoryToken(key.id) && key.bytes.size == 32)
        val bytes = key.epoch.encodeToByteArray() + key.id.encodeToByteArray() + key.bytes
        try { write(scope, bytes) } finally { bytes.fill(0) }
    }

    private fun <T> read(action: (OmemoStorage.Rows) -> T): T? =
        synchronized(omemoStoreLock) {
            if (!storage.exists()) null else storage.transact(action = action)
        }

    private fun <T> edit(action: (OmemoStorage.Rows) -> T): T =
        synchronized(omemoStoreLock) { storage.transact(create = true, action = action) }
}
