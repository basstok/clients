package com.basstok.app

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec

// Server-bound enrollment, then one
// challenge signature with the same hardware key for every explicit code send.
internal class AndroidPhoneInstallation {
    private val keyStore: KeyStore
        get() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    fun existingKeyId(): String? {
        val store = keyStore
        val certificate = store.getCertificate(Alias) as? X509Certificate ?: return null
        val certificates = store.getCertificateChain(Alias) ?: return null
        if (certificates.any { it !is X509Certificate || it.notAfter.time <= System.currentTimeMillis() }) return null
        return androidPhoneKeyId(certificate.publicKey.encoded)
    }

    fun enroll(challenge: String): Enrollment {
        val parameters = KeyGenParameterSpec.Builder(Alias, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setAttestationChallenge(androidPhoneAttestationChallenge(challenge))
            .build()
        val key = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
            .apply { initialize(parameters) }.generateKeyPair()
        check(isHardwareBacked(key.private))
        val certificates = checkNotNull(keyStore.getCertificateChain(Alias))
        require(certificates.size in 2..8)
        val bytes = certificates.map { it.encoded }
        require(bytes.all { it.size in 1..8_192 } && bytes.sumOf { it.size } <= 24_576)
        return Enrollment(androidPhoneKeyId(key.public.encoded), bytes.map(::phoneBase64Url))
    }

    fun sign(keyId: String, message: ByteArray): String {
        val store = keyStore
        val certificate = checkNotNull(store.getCertificate(Alias))
        check(androidPhoneKeyId(certificate.publicKey.encoded) == keyId)
        val key = checkNotNull(store.getKey(Alias, null) as? PrivateKey)
        check(isHardwareBacked(key))
        val signature = Signature.getInstance("SHA256withECDSA").run {
            initSign(key)
            update(message)
            sign()
        }
        require(signature.size in 8..72)
        return phoneBase64Url(signature)
    }

    @Suppress("DEPRECATION")
    private fun isHardwareBacked(key: PrivateKey): Boolean =
        KeyFactory.getInstance(key.algorithm, "AndroidKeyStore").getKeySpec(key, KeyInfo::class.java).isInsideSecureHardware

    class Enrollment(val keyId: String, val chain: List<String>)

    private companion object {
        const val Alias = "com.basstok.app.phone-verification"
    }
}
