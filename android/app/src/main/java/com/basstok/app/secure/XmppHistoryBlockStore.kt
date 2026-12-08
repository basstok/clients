package com.basstok.app.secure

import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import com.basstok.app.resultAwait
import com.google.android.gms.auth.blockstore.Blockstore
import com.google.android.gms.auth.blockstore.BlockstoreClient
import com.google.android.gms.auth.blockstore.DeleteBytesRequest
import com.google.android.gms.auth.blockstore.RetrieveBytesRequest
import com.google.android.gms.auth.blockstore.StoreBytesData
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withTimeoutOrNull

internal enum class XmppHistoryKeyStatus { Available, Missing, Ineligible }

internal class XmppHistoryProviderKey(val status: XmppHistoryKeyStatus, val bytes: ByteArray? = null)

internal interface XmppHistoryKeyProvider {
    suspend fun available(): Boolean
    suspend fun get(epoch: String, keyId: String): XmppHistoryProviderKey
    suspend fun put(key: XmppHistoryKey): Boolean
    suspend fun remove(epoch: String, keyId: String): Boolean
}

/** Google Play services stores only the dedicated history key at an exact owner/generation name. */
internal class XmppHistoryBlockStore(context: Context, private val origin: String, private val owner: XmppHistoryOwner) :
    XmppHistoryKeyProvider {
    private val app = context.applicationContext

    override suspend fun available(): Boolean = eligibleClient() != null

    override suspend fun get(epoch: String, keyId: String): XmppHistoryProviderKey {
        val client = eligibleClient() ?: return XmppHistoryProviderKey(XmppHistoryKeyStatus.Ineligible)
        val reference = keyName(epoch, keyId)
        val items = attempt {
            client.retrieveBytes(RetrieveBytesRequest.Builder().setKeys(listOf(reference)).build())
                .resultAwait().blockstoreDataMap
        } ?: return XmppHistoryProviderKey(XmppHistoryKeyStatus.Ineligible)
        val saved = items[reference]?.bytes ?: return XmppHistoryProviderKey(XmppHistoryKeyStatus.Missing)
        return try {
            if (saved.size == 32) XmppHistoryProviderKey(XmppHistoryKeyStatus.Available, saved.copyOf())
            else XmppHistoryProviderKey(XmppHistoryKeyStatus.Ineligible)
        } finally { saved.fill(0) }
    }

    override suspend fun put(key: XmppHistoryKey): Boolean {
        val client = eligibleClient() ?: return false
        val reference = keyName(key.epoch, key.id)
        // The provider may marshal its input after this coroutine is canceled.
        val copy = key.bytes.copyOf()
        return attempt {
            val operation = try {
                val data = StoreBytesData.Builder().setKey(reference).setBytes(copy).setShouldBackupToCloud(true).build()
                client.storeBytes(data)
            } catch (failure: Exception) {
                copy.fill(0)
                throw failure
            }
            operation.addOnCompleteListener { copy.fill(0) }
            operation.resultAwait()
        } == key.bytes.size
    }

    override suspend fun remove(epoch: String, keyId: String): Boolean {
        val client = client() ?: return Build.VERSION.SDK_INT < 28
        val request = DeleteBytesRequest.Builder().setKeys(listOf(keyName(epoch, keyId))).build()
        // A successful false result already confirms that the exact item is absent.
        return attempt { client.deleteBytes(request).resultAwait() } != null
    }

    internal fun keyName(epoch: String, keyId: String): String {
        require(isHistoryToken(epoch) && isHistoryToken(keyId))
        return "com.basstok.messages.history.v1." +
            omemoScopeKey(*omemoOwnerScope(origin, owner.member, owner.jid), epoch, keyId)
    }

    private fun client(): BlockstoreClient? =
        if (GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(app) == ConnectionResult.SUCCESS)
            Blockstore.getClient(app) else null

    private suspend fun eligibleClient(): BlockstoreClient? {
        if (Build.VERSION.SDK_INT < 28 || app.getSystemService(KeyguardManager::class.java)?.isDeviceSecure != true)
            return null
        val client = client() ?: return null
        return client.takeIf { attempt { it.isEndToEndEncryptionAvailable().resultAwait() } == true }
    }

    private suspend fun <Value> attempt(read: suspend () -> Value): Value? = try {
        withTimeoutOrNull(5_000) { read() }
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    }
}
