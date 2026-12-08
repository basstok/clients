package com.basstok.app.session

import com.basstok.app.localized
import com.basstok.app.PendingAccountCreation
import com.basstok.app.NearbyNewsOwner

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import com.basstok.app.api.OriginSession
import com.basstok.app.model.CallerIdChoice
import com.basstok.app.model.MemberIdentity
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.conflate
import org.json.JSONArray
import org.json.JSONObject

/** Private origin-bound access; the server remains canonical. */
class ClientSettings(context: Context) {
    private val preferences = context.getSharedPreferences("basstok-client", Context.MODE_PRIVATE)
    private class SavedSession(val accountId: String, val token: String)

    // Only the deliberate choice
    // and its local owner are persisted. No device fix or location history.
    internal fun nearbyNewsEnabled(owner: NearbyNewsOwner): Boolean = synchronized(sessionLock) {
        preferences.getString("nearby-news-owner", null)?.let { encoded ->
            runCatching {
                val saved = JSONObject(encoded)
                saved.getString("origin") == owner.origin && saved.getString("account_id") == owner.accountId &&
                    (saved.opt("member_id") as? String) == owner.memberId
            }.getOrDefault(false)
        } == true
    }

    internal fun setNearbyNewsEnabled(owner: NearbyNewsOwner, enabled: Boolean): Boolean = synchronized(sessionLock) {
        val edit = preferences.edit()
        if (enabled) edit.putString("nearby-news-owner", JSONObject().put("origin", owner.origin)
            .put("account_id", owner.accountId).put("member_id", owner.memberId).toString())
        else if (nearbyNewsEnabled(owner)) edit.remove("nearby-news-owner")
        edit.commit()
    }

    // The only sponsored identity preference belongs to an exact local session
    // owner. Store no phone number or verification proof.
    internal fun callerIdChoice(origin: String, owner: MemberIdentity): CallerIdChoice = synchronized(sessionLock) {
        val value = preferences.getString("verified-caller-id-owner", null)
        val matches = value?.let { runCatching {
            val saved = JSONObject(it)
            saved.getString("origin") == origin && saved.getString("account_id") == owner.accountId &&
                saved.getString("member_id") == owner.memberId
        }.getOrDefault(false) } == true
        if (matches) CallerIdChoice.VerifiedPersonal else CallerIdChoice.Basstok
    }

    internal fun saveCallerIdChoice(origin: String, owner: MemberIdentity, choice: CallerIdChoice) = synchronized(sessionLock) {
        val edit = preferences.edit()
        if (choice == CallerIdChoice.VerifiedPersonal) {
            edit.putString("verified-caller-id-owner", JSONObject().put("origin", origin)
                .put("account_id", owner.accountId).put("member_id", owner.memberId).toString())
        } else if (callerIdChoice(origin, owner) == CallerIdChoice.VerifiedPersonal) {
            edit.remove("verified-caller-id-owner")
        }
        check(edit.commit())
    }

    internal fun pendingCreation(): PendingAccountCreation? = synchronized(sessionLock) {
        val encoded = preferences.getString("pending-creation", null) ?: return@synchronized null
        require(encoded.length <= 2048)
        val envelope = JSONObject(encoded)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, sessionKey(), GCMParameterSpec(GCM_TAG_BITS,
            Base64.decode(envelope.getString("iv"), Base64.NO_WRAP)))
        cipher.updateAAD("basstok.pending-creation".toByteArray(Charsets.UTF_8))
        val input = JSONObject(cipher.doFinal(Base64.decode(envelope.getString("data"), Base64.NO_WRAP)).toString(Charsets.UTF_8))
        PendingAccountCreation(input.getString("hostname"), input.getString("completion")).also {
            require(it.completion.matches(Regex("[a-f0-9]{64}")))
            require(it.hostname.isEmpty() || it.hostname.matches(Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.basstok\\.com")))
        }
    }

    internal fun savePendingCreation(input: PendingAccountCreation) = synchronized(sessionLock) {
        require(input.hostname.length <= 253 && input.completion.matches(Regex("[a-f0-9]{64}")))
        val plaintext = JSONObject().put("hostname", input.hostname).put("completion", input.completion).toString()
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, sessionKey())
        cipher.updateAAD("basstok.pending-creation".toByteArray(Charsets.UTF_8))
        val envelope = JSONObject().put("iv", Base64.encodeToString(cipher.iv, Base64.NO_WRAP))
            .put("data", Base64.encodeToString(cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP))
        check(preferences.edit().putString("pending-creation", envelope.toString()).commit())
    }

    internal fun clearPendingCreation(input: PendingAccountCreation) = synchronized(sessionLock) {
        if (pendingCreation() == input) check(preferences.edit().remove("pending-creation").commit())
    }

    // Hints, never authority.
    fun recentBasstoks(): List<String> = preferences.getString("recent-origins", null)
        ?.split('\n')?.filter { it.isNotBlank() && it.length <= MAX_ORIGIN_LENGTH }?.take(12).orEmpty()

    @Synchronized
    fun rememberBasstok(origin: String): List<String> {
        require(origin.length <= MAX_ORIGIN_LENGTH && !origin.contains('\n'))
        val values = (listOf(origin) + recentBasstoks().filter { it != origin }).take(12)
        check(preferences.edit().putString("recent-origins", values.joinToString("\n")).commit())
        return values
    }

    var serverUrl: String?
        get() = synchronized(sessionLock) { preferences.getString(SERVER_URL, null) }
        set(value) = synchronized(sessionLock) {
            require(value == null || value.length <= MAX_ORIGIN_LENGTH)
            val edit = preferences.edit()
            if (value == null) edit.remove(SERVER_URL) else edit.putString(SERVER_URL, value)
            check(edit.commit()) { localized("The community address could not be saved.") }
        }

    fun selectServer(origin: String, retainSession: Boolean) = synchronized(sessionLock) {
        require(origin.isNotBlank() && origin.length <= MAX_ORIGIN_LENGTH)
        val edit = preferences.edit().putString(SERVER_URL, origin)
        if (!retainSession) {
            storeSessions(readSessions().apply { remove(origin) }, edit)
        } else check(edit.commit()) { localized("The community connection could not be saved.") }
    }

    fun selectServerIfSessionMatches(
        origin: String,
        expectedSession: OriginSession?,
        selectedSession: OriginSession?,
    ): Boolean = synchronized(sessionLock) {
        if (session() != expectedSession || selectedSession != null &&
            (selectedSession.origin != origin || session(origin) != selectedSession)) return@synchronized false
        selectServer(origin, retainSession = selectedSession != null)
        true
    }

    fun session(): OriginSession? = synchronized(sessionLock) {
        preferences.getString(SERVER_URL, null)?.let { session(it) }
    }

    fun session(origin: String): OriginSession? = synchronized(sessionLock) {
        readSessions()[origin]?.let { OriginSession(origin, it.token) }
    }

    fun session(origin: String, accountId: String): OriginSession? = synchronized(sessionLock) {
        readSessions()[origin]?.takeIf { it.accountId == accountId }?.let { OriginSession(origin, it.token) }
    }

    internal fun savedNewsSessions(): List<Pair<String, OriginSession>> = synchronized(sessionLock) {
        readSessions().map { (origin, entry) ->
            entry.accountId to OriginSession(origin, entry.token)
        }
    }

    internal fun savedSessionChanges() = callbackFlow {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == SESSION_CIPHERTEXT || key == null) trySend(Unit)
        }
        preferences.registerOnSharedPreferenceChangeListener(listener)
        trySend(Unit)
        awaitClose { preferences.unregisterOnSharedPreferenceChangeListener(listener) }
    }.conflate()

    private fun readSessions(): MutableMap<String, SavedSession> {
        if (unsafeRetryStateQuarantined()) {
            // A Keystore-backed marker is independent of the preference file
            // that failed. Refuse every old or newly written ciphertext until
            // both retry stores have been durably cleared.
            invalidateSessionKeyBestEffort()
            try {
                clearAllSessions()
            } catch (_: Exception) {
                // The quarantine marker remains authoritative.
            }
            return linkedMapOf()
        }
        val ciphertext = preferences.getString(SESSION_CIPHERTEXT, null)
        val iv = preferences.getString(SESSION_IV, null)
        if (ciphertext == null && iv == null) return linkedMapOf()
        return runCatching {
            requireNotNull(ciphertext)
            require(ciphertext.length <= MAX_ENCODED_LENGTH && iv?.length == 16)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(
                Cipher.DECRYPT_MODE,
                sessionKey(),
                GCMParameterSpec(GCM_TAG_BITS, Base64.decode(requireNotNull(iv), Base64.NO_WRAP)),
            )
            cipher.updateAAD(SESSION_ASSOCIATED_DATA.toByteArray(Charsets.UTF_8))
            val plaintext = cipher.doFinal(Base64.decode(ciphertext, Base64.NO_WRAP))
            require(plaintext.size <= MAX_PLAINTEXT_LENGTH)
            val encoded = JSONArray(plaintext.toString(Charsets.UTF_8))
            require(encoded.length() <= MAX_SAVED_ACCOUNTS)
            linkedMapOf<String, SavedSession>().apply {
                repeat(encoded.length()) { index ->
                    val entry = encoded.getJSONObject(index)
                    require(entry.length() == 3)
                    val origin = entry.get("origin") as String
                    val accountId = entry.get("account_id") as String
                    val token = entry.get("token") as String
                    require(origin.isNotBlank() && origin.length <= MAX_ORIGIN_LENGTH)
                    require(accountId.isNotBlank() && accountId.length <= 128)
                    require(token.isNotBlank() && token.length <= MAX_TOKEN_LENGTH)
                    require(put(origin, SavedSession(accountId, token)) == null)
                }
            }
        }.getOrElse {
            // A missing/revoked Android Keystore key is the terminal
            // fail-closed path for persisted retry state. Preference cleanup
            // is useful housekeeping, but a failed filesystem commit must not
            // turn an undecryptable credential back into an authenticated
            // session or prevent startup from refusing it.
            try {
                clearAllSessions()
            } catch (_: Exception) {
                // The key mismatch already made the credential unusable.
            }
            linkedMapOf()
        }
    }

    fun saveSession(origin: String, token: String, accountId: String) = synchronized(sessionLock) {
        saveSessionToVault(OriginSession(origin, token), accountId, preferences.edit().putString(SERVER_URL, origin))
    }

    internal fun saveBackgroundSessionIfCurrent(
        source: OriginSession, expectedDestination: OriginSession?, admitted: OriginSession, accountId: String,
    ): Boolean = synchronized(sessionLock) {
        require(source.origin != admitted.origin)
        if (session() != source || session(admitted.origin) != expectedDestination ||
            session(admitted.origin, accountId) != expectedDestination) return@synchronized false
        saveSessionToVault(admitted, accountId, preferences.edit())
        true
    }

    internal fun restoreBackgroundSession(
        previous: OriginSession?, candidate: OriginSession, accountId: String,
    ) {
        require(previous == null || previous.origin == candidate.origin)
        synchronized(sessionLock) {
            if (session(candidate.origin, accountId) != candidate) return@synchronized
            if (previous == null) clearSessionIfMatches(candidate.origin, candidate.token)
            else saveSessionToVault(previous, accountId, preferences.edit())
        }
    }

    private fun saveSessionToVault(session: OriginSession, accountId: String, edit: SharedPreferences.Editor) {
        val (origin, token) = session
        require(origin.isNotBlank() && origin.length <= MAX_ORIGIN_LENGTH)
        require(accountId.isNotBlank() && accountId.length <= 128)
        require(token.isNotBlank() && token.length <= MAX_TOKEN_LENGTH)
        check(!unsafeRetryStateQuarantined()) {
            localized("Saved retry state must be cleared before signing in again.")
        }
        val sessions = readSessions()
        check(origin in sessions || sessions.size < MAX_SAVED_ACCOUNTS) {
            localized("Too many saved Accounts. Sign out of an Account before adding another.")
        }
        sessions[origin] = SavedSession(accountId, token)
        storeSessions(sessions, edit)
    }

    private fun storeSessions(sessions: Map<String, SavedSession>, edit: SharedPreferences.Editor = preferences.edit()) {
        if (sessions.isEmpty()) {
            check(edit.remove(SESSION_CIPHERTEXT).remove(SESSION_IV).commit()) {
                localized("The encrypted session could not be cleared.")
            }
            return
        }
        require(sessions.size <= MAX_SAVED_ACCOUNTS)
        val plaintext = JSONArray().apply {
            sessions.forEach { (origin, session) ->
                put(JSONObject().put("origin", origin).put("account_id", session.accountId).put("token", session.token))
            }
        }.toString().toByteArray(Charsets.UTF_8)
        require(plaintext.size <= MAX_PLAINTEXT_LENGTH)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, sessionKey())
        cipher.updateAAD(SESSION_ASSOCIATED_DATA.toByteArray(Charsets.UTF_8))
        val ciphertext = cipher.doFinal(plaintext)
        check(
            edit.putString(SESSION_CIPHERTEXT, Base64.encodeToString(ciphertext, Base64.NO_WRAP))
                .putString(SESSION_IV, Base64.encodeToString(cipher.iv, Base64.NO_WRAP))
                .commit(),
        ) { localized("The encrypted session could not be saved.") }
    }

    fun clearSession() = synchronized(sessionLock) {
        preferences.getString(SERVER_URL, null)?.let { origin ->
            storeSessions(readSessions().apply { remove(origin) })
        }
        Unit
    }

    fun clearAllSessions() = synchronized(sessionLock) {
        check(
            preferences.edit()
                .remove(SESSION_CIPHERTEXT)
                .remove(SESSION_IV)
                .commit(),
        ) { localized("The encrypted session could not be cleared.") }
    }

    fun clearSessionIfMatches(origin: String, token: String) = synchronized(sessionLock) {
        val sessions = readSessions()
        if (sessions[origin]?.token == token) storeSessions(sessions.apply { remove(origin) })
    }

    /**
     * Persists an authentication-refusal marker independently of the
     * SharedPreferences file that contains retry and session bytes, then also
     * invalidates the current encryption key where possible. This is reserved
     * for terminal local-persistence failures.
     */
    fun quarantineSessionForUnsafeRetryState() = synchronized(sessionLock) {
        ensureKey(RETRY_QUARANTINE_ALIAS)
        val keyStore = KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }
        check(keyStore.containsAlias(RETRY_QUARANTINE_ALIAS)) {
            localized("The unsafe retry-state quarantine could not be persisted.")
        }
        invalidateSessionKeyBestEffort()
    }

    fun unsafeRetryStateQuarantined(): Boolean = synchronized(sessionLock) {
        KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }
            .containsAlias(RETRY_QUARANTINE_ALIAS)
    }

    fun clearUnsafeRetryStateQuarantine() = synchronized(sessionLock) {
        val keyStore = KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }
        if (keyStore.containsAlias(RETRY_QUARANTINE_ALIAS)) {
            keyStore.deleteEntry(RETRY_QUARANTINE_ALIAS)
        }
        check(!keyStore.containsAlias(RETRY_QUARANTINE_ALIAS)) {
            localized("The unsafe retry-state quarantine could not be cleared.")
        }
    }

    private fun sessionKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }
        (keyStore.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        return ensureKey(KEY_ALIAS)
    }

    private fun ensureKey(alias: String): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }
        (keyStore.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEY_STORE).run {
            init(
                KeyGenParameterSpec.Builder(
                    alias,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setRandomizedEncryptionRequired(true)
                    .build(),
            )
            generateKey()
        }
    }

    private fun invalidateSessionKeyBestEffort() {
        try {
            val keyStore = KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }
            if (keyStore.containsAlias(KEY_ALIAS)) keyStore.deleteEntry(KEY_ALIAS)
        } catch (_: Exception) {
            // The independent quarantine alias still forces startup and every
            // future session save to fail closed.
        }
    }

    private companion object {
        val sessionLock = Any()
        const val SERVER_URL = "server-url"
        const val SESSION_CIPHERTEXT = "session-ciphertext"
        const val SESSION_IV = "session-iv"
        const val SESSION_ASSOCIATED_DATA = "basstok-account-sessions"
        const val ANDROID_KEY_STORE = "AndroidKeyStore"
        const val KEY_ALIAS = "basstok-session-v2"
        const val RETRY_QUARANTINE_ALIAS = "basstok-unsafe-retry-quarantine-v1"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val GCM_TAG_BITS = 128
        const val MAX_ORIGIN_LENGTH = 2048
        const val MAX_TOKEN_LENGTH = 4096
        const val MAX_SAVED_ACCOUNTS = 12
        const val MAX_PLAINTEXT_LENGTH = 262144
        const val MAX_ENCODED_LENGTH = (MAX_PLAINTEXT_LENGTH + GCM_TAG_BITS / 8 + 2) / 3 * 4
    }
}
