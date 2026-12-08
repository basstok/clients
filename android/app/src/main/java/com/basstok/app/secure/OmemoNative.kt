package com.basstok.app.secure

import java.nio.ByteBuffer

internal object OmemoNative {
    init { System.loadLibrary("basstok_omemo_jni") }

    external fun open(device: ByteArray, peer: ByteArray): Long
    external fun close(handle: Long)
    external fun snapshot(handle: Long, peer: Boolean): ByteArray?
    external fun bundle(handle: Long): ByteArray?
    external fun encrypt(handle: Long, identity: ByteArray, first: ByteArray?, body: ByteArray): ByteArray?
    external fun createPayload(body: ByteArray, encrypted: ByteArray): Long
    external fun closePayload(handle: Long)
    external fun wrapPayload(handle: Long, identity: ByteArray, first: ByteArray?, payload: Long): ByteArray?
    external fun decrypt(handle: Long, identity: ByteArray, prekey: Boolean, key: ByteArray,
                         iv: ByteArray, payload: ByteArray): ByteArray?
}

internal const val OmemoPublicKeySize = 33
internal const val OmemoSignatureSize = 64
internal const val OmemoMaxState = 128 * 1024
internal const val OmemoMaxBody = 64 * 1024
internal const val OmemoMaxKey = 2048
private const val OmemoGroupIvBytes = 12

/** One in-memory OMEMO payload, shared only by the selected device wraps. */
internal class OmemoGroupPayload(body: ByteArray) : AutoCloseable {
    private val wire = ByteArray(OmemoGroupIvBytes + body.size.also { require(it in 1..OmemoMaxBody) })
    private var handle = OmemoNative.createPayload(body, wire).also { check(it != 0L) }

    fun iv() = wire.copyOfRange(0, OmemoGroupIvBytes)
    fun ciphertext() = wire.copyOfRange(OmemoGroupIvBytes, wire.size)

    fun wrap(device: Long, identity: OmemoPublicKey, first: OmemoInitialKey?): OmemoEnvelope {
        check(handle != 0L)
        val encoded = checkNotNull(OmemoNative.wrapPayload(device, identity.bytes(), first?.encoded(), handle))
        val input = ByteBuffer.wrap(encoded)
        val envelope = checkNotNull(OmemoEnvelope.read(input))
        check(!input.hasRemaining())
        return envelope
    }

    override fun close() {
        OmemoNative.closePayload(handle)
        handle = 0
    }
}

internal fun ByteBuffer.bytes(size: Int): ByteArray {
    require(size in 0..remaining())
    return ByteArray(size).also { get(it) }
}

internal class OmemoPublicKey(value: ByteArray) {
    private val encoded = value.copyOf()
    init { require(encoded.size == OmemoPublicKeySize && encoded[0] == 5.toByte()) }
    internal fun bytes() = encoded.copyOf()
    override fun equals(other: Any?) = other is OmemoPublicKey && encoded.contentEquals(other.encoded)
    override fun hashCode() = encoded.contentHashCode()
}

internal class OmemoPreKey(val id: UInt, val key: OmemoPublicKey) {
    init { require(id != 0u) }
}

internal class OmemoInitialKey(val signed: OmemoPreKey, signature: ByteArray, val oneTime: OmemoPreKey) {
    private val signature = signature.copyOf()
    init { require(this.signature.size == OmemoSignatureSize) }

    internal fun encoded() = ByteBuffer.allocate(8 + 2 * OmemoPublicKeySize + OmemoSignatureSize)
        .putInt(signed.id.toInt()).put(signed.key.bytes()).put(signature)
        .putInt(oneTime.id.toInt()).put(oneTime.key.bytes()).array()
}

internal class OmemoBundle(val device: Int, encoded: ByteArray) {
    private val input = ByteBuffer.wrap(encoded)
    val identity = OmemoPublicKey(input.bytes(OmemoPublicKeySize))
    val signed = OmemoPreKey(input.int.toUInt(), OmemoPublicKey(input.bytes(OmemoPublicKeySize)))
    val signature = input.bytes(OmemoSignatureSize)
    val prekeys = List(100) {
        OmemoPreKey(input.int.toUInt(), OmemoPublicKey(input.bytes(OmemoPublicKeySize)))
    }

    init { require(!input.hasRemaining()) }
}

internal class OmemoEnvelope(val prekey: Boolean, bytes: ByteArray) {
    private val key = bytes.copyOf()
    init { require(key.size in 1..OmemoMaxKey) }

    fun bytes() = key.copyOf()
    internal fun append(out: ByteBuffer) { out.put(if (prekey) 1.toByte() else 0.toByte()).putInt(key.size).put(key) }

    companion object {
        internal fun read(input: ByteBuffer): OmemoEnvelope? {
            val prekey = input.get().toInt()
            val size = input.int
            require(prekey in 0..1 && size in 0..OmemoMaxKey)
            return if (size > 0) OmemoEnvelope(prekey == 1, input.bytes(size)) else null
        }
    }
}

internal class OmemoMessage(val envelope: OmemoEnvelope, iv: ByteArray, payload: ByteArray) {
    private val nonce = iv.copyOf()
    private val ciphertext = payload.copyOf()
    init {
        require(nonce.size == 12 || nonce.size == 16)
        require(ciphertext.size <= OmemoMaxBody)
    }

    fun iv() = nonce.copyOf()
    fun payload() = ciphertext.copyOf()

    internal fun encoded(): ByteArray {
        val result = ByteBuffer.allocate(5 + envelope.bytes().size + 1 + nonce.size + ciphertext.size)
        envelope.append(result)
        return result.put(nonce.size.toByte()).put(nonce).put(ciphertext).array()
    }

    companion object {
        internal fun read(input: ByteBuffer, stored: Boolean): OmemoMessage {
            val envelope = requireNotNull(OmemoEnvelope.read(input))
            val nonce = input.bytes(if (stored) input.get().toInt() else 12)
            return OmemoMessage(envelope, nonce, input.bytes(input.remaining()))
        }
    }
}
