package com.basstok.app.secure

import android.content.ContentValues
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.system.Os
import android.system.OsConstants.O_RDONLY
import java.io.File
import java.nio.ByteBuffer
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

private const val recordVersion: Byte = 1
private const val nonceSize = 12
private const val tagSize = 16
private const val maximumRecord = OmemoMaxState + 2 * (OmemoMaxBody + OmemoMaxKey) + 2048
private val preserveCorruptState = DatabaseErrorHandler { throw SQLiteDatabaseCorruptException() }

/** One private SQLite transaction owns the device prekeys, peer ratchet and pending receipt. */
internal class OmemoStorage(private val directory: File, private val owner: String) {
    fun exists(): Boolean = File(directory, "state.db").isFile

    fun <T> transact(create: Boolean = false, action: (Rows) -> T): T {
        val file = File(directory, "state.db")
        if (create && !directory.exists()) check(directory.mkdir() || directory.isDirectory)
        check(create || file.isFile)
        val flags = SQLiteDatabase.NO_LOCALIZED_COLLATORS or
            (if (create) SQLiteDatabase.CREATE_IF_NECESSARY else 0)
        return SQLiteDatabase.openDatabase(file.path, null, flags, preserveCorruptState).use { db ->
            db.rawQuery("PRAGMA journal_mode=DELETE", null).use { cursor ->
                check(cursor.moveToFirst() && cursor.getString(0) == "delete")
            }
            db.execSQL("PRAGMA synchronous=FULL")
            db.rawQuery("PRAGMA synchronous", null).use { cursor ->
                check(cursor.moveToFirst() && cursor.getInt(0) >= 2)
            }
            db.beginTransaction()
            val result = try {
                if (create) db.execSQL("CREATE TABLE IF NOT EXISTS state (scope TEXT PRIMARY KEY, sealed BLOB NOT NULL)")
                action(Rows(db, owner, create)).also { db.setTransactionSuccessful() }
            } finally {
                db.endTransaction()
            }
            syncDirectory(directory)
            if (create) syncDirectory(checkNotNull(directory.parentFile))
            result
        }
    }

    private fun syncDirectory(path: File) {
        check(path.isDirectory)
        val descriptor = Os.open(path.path, O_RDONLY, 0)
        try { Os.fsync(descriptor) } finally { Os.close(descriptor) }
    }

    internal class Rows(private val db: SQLiteDatabase, private val owner: String, private val create: Boolean) {
        private var wrappingKey: SecretKey? = null

        fun read(scope: String): ByteArray? = db.rawQuery(
            "SELECT sealed FROM state WHERE scope = ?", arrayOf(scope),
        ).use { cursor ->
            if (!cursor.moveToFirst()) return@use null
            val encoded = cursor.getBlob(0)
            check(encoded.size in 2 + nonceSize + tagSize..1 + nonceSize + tagSize + maximumRecord)
            val input = ByteBuffer.wrap(encoded)
            check(input.get() == recordVersion)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key(createIfMissing = false), GCMParameterSpec(128, input.bytes(nonceSize)))
            cipher.updateAAD(aad(scope))
            cipher.doFinal(encoded, input.position(), input.remaining())
        }

        fun write(scope: String, clear: ByteArray) {
            require(clear.size in 1..maximumRecord)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key(createIfMissing = create))
            check(cipher.iv.size == nonceSize)
            cipher.updateAAD(aad(scope))
            val encrypted = cipher.doFinal(clear)
            val sealed = ByteBuffer.allocate(1 + nonceSize + encrypted.size)
                .put(recordVersion).put(cipher.iv).put(encrypted).array()
            val values = ContentValues().also {
                it.put("scope", scope)
                it.put("sealed", sealed)
            }
            check(db.insertWithOnConflict("state", null, values, SQLiteDatabase.CONFLICT_REPLACE) >= 0)
        }

        fun containsState(): Boolean = db.rawQuery("SELECT 1 FROM state LIMIT 1", null)
            .use { it.moveToFirst() }

        fun recoveryOutbox(next: Long?): String? {
            val lower = next?.let(::xmppHistoryOutboxKey) ?: XmppHistoryOutboxPrefix
            return db.rawQuery("SELECT scope FROM state WHERE scope > ? AND scope < ? ORDER BY scope LIMIT 1",
                arrayOf(lower, XmppHistoryOutboxEnd)).use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        }

        fun remove(scope: String) { db.delete("state", "scope = ?", arrayOf(scope)) }

        private fun aad(scope: String) = "basstok-omemo-$recordVersion/$owner/$scope".encodeToByteArray()

        private fun key(createIfMissing: Boolean): SecretKey {
            wrappingKey?.let { return it }
            val alias = "basstok.omemo.v1.$owner"
            val store = KeyStore.getInstance("AndroidKeyStore").also { it.load(null) }
            (store.getKey(alias, null) as? SecretKey)?.let {
                wrappingKey = it
                return it
            }
            check(createIfMissing)
            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
                init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build())
                generateKey()
            }.also { wrappingKey = it }
        }
    }
}
