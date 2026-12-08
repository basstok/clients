/* Copyright (c) Basstok contributors. SPDX-License-Identifier: MIT */
#include "legacy.h"

#include <jni.h>
#include <openssl/crypto.h>
#include <stdint.h>
#include <string.h>

struct input {
    uint8_t *data;
    size_t size;
};

static bool read_bytes(JNIEnv *env, jbyteArray value, size_t minimum, size_t maximum, struct input *out) {
    const jsize size = value ? (*env)->GetArrayLength(env, value) : 0;
    if ((size_t)size < minimum || (size_t)size > maximum) return false;
    if (!size) return true;
    out->data = OPENSSL_malloc((size_t)size);
    if (!out->data) return false;
    out->size = (size_t)size;
    (*env)->GetByteArrayRegion(env, value, 0, size, (jbyte *)out->data);
    return !(*env)->ExceptionCheck(env);
}

static void discard(struct input *input) {
    OPENSSL_clear_free(input->data, input->size);
}

static jbyteArray make_bytes(JNIEnv *env, const uint8_t *data, size_t size) {
    jbyteArray result = (*env)->NewByteArray(env, (jsize)size);
    if (result && size) (*env)->SetByteArrayRegion(env, result, 0, (jsize)size, (const jbyte *)data);
    return result;
}

static struct basstok_omemo *handle(jlong value) {
    return (struct basstok_omemo *)(uintptr_t)value;
}

static uint32_t take_uint32(const uint8_t **in) {
    const uint8_t *p = *in;
    *in += 4;
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static void put_uint32(uint8_t **out, uint32_t value) {
    *(*out)++ = (uint8_t)(value >> 24);
    *(*out)++ = (uint8_t)(value >> 16);
    *(*out)++ = (uint8_t)(value >> 8);
    *(*out)++ = (uint8_t)value;
}

static void put_bytes(uint8_t **out, const void *data, size_t size) {
    memcpy(*out, data, size);
    *out += size;
}

JNIEXPORT jlong JNICALL Java_com_basstok_app_secure_OmemoNative_open(
    JNIEnv *env, jobject self, jbyteArray store_bytes, jbyteArray peer_bytes) {
    (void)self;
    struct input store = {0}, peer = {0};
    struct basstok_omemo *instance = NULL;
    if (read_bytes(env, store_bytes, 0, BasstokOmemoMaxState, &store) &&
        read_bytes(env, peer_bytes, 0, BasstokOmemoMaxState, &peer)) {
        instance = basstok_omemo_open(store.data, store.size, peer.data, peer.size);
    }
    discard(&store);
    discard(&peer);
    return (jlong)(uintptr_t)instance;
}

JNIEXPORT void JNICALL Java_com_basstok_app_secure_OmemoNative_close(
    JNIEnv *env, jobject self, jlong instance) {
    (void)env;
    (void)self;
    if (instance) basstok_omemo_close(handle(instance));
}

JNIEXPORT jbyteArray JNICALL Java_com_basstok_app_secure_OmemoNative_snapshot(
    JNIEnv *env, jobject self, jlong value, jboolean peer) {
    (void)self;
    struct basstok_omemo *instance = handle(value);
    if (!instance) return NULL;
    size_t (*save)(const struct basstok_omemo *, uint8_t *, size_t) =
        peer ? basstok_omemo_save_peer : basstok_omemo_save_store;
    const size_t size = save(instance, NULL, 0);
    if (!size || size > BasstokOmemoMaxState) return NULL;
    uint8_t *data = OPENSSL_malloc(size);
    if (!data) return NULL;
    const jbyteArray result = save(instance, data, size) == size ? make_bytes(env, data, size) : NULL;
    OPENSSL_clear_free(data, size);
    return result;
}

JNIEXPORT jbyteArray JNICALL Java_com_basstok_app_secure_OmemoNative_bundle(
    JNIEnv *env, jobject self, jlong value) {
    (void)self;
    struct basstok_omemo *instance = handle(value);
    struct basstok_omemo_bundle bundle;
    if (!instance || basstok_omemo_bundle(instance, &bundle)) return NULL;
    uint8_t data[4 + 2 * BasstokOmemoPublicKey + BasstokOmemoSignature +
                 BasstokOmemoPreKeys * (4 + BasstokOmemoPublicKey)];
    uint8_t *out = data;
    put_bytes(&out, bundle.identity, sizeof(bundle.identity));
    put_uint32(&out, bundle.signed_id);
    put_bytes(&out, bundle.signed_key, sizeof(bundle.signed_key));
    put_bytes(&out, bundle.signature, sizeof(bundle.signature));
    for (size_t i = 0; i < BasstokOmemoPreKeys; ++i) {
        put_uint32(&out, bundle.prekey_ids[i]);
        put_bytes(&out, bundle.prekeys[i], sizeof(bundle.prekeys[i]));
    }
    return make_bytes(env, data, sizeof(data));
}

static bool parse_initial_key(const struct input *encoded, struct basstok_omemo_bob *bundle) {
    const size_t expected = 8 + 2 * BasstokOmemoPublicKey + BasstokOmemoSignature;
    if (encoded->size != expected) return false;
    const uint8_t *in = encoded->data;
    bundle->signed_id = take_uint32(&in);
    memcpy(bundle->signed_key, in, sizeof(bundle->signed_key));
    in += sizeof(bundle->signed_key);
    memcpy(bundle->signature, in, sizeof(bundle->signature));
    in += sizeof(bundle->signature);
    bundle->prekey_id = take_uint32(&in);
    memcpy(bundle->prekey, in, sizeof(bundle->prekey));
    return true;
}

static void put_envelope(uint8_t **out, const struct basstok_omemo_key *key) {
    *(*out)++ = (uint8_t)key->prekey;
    put_uint32(out, (uint32_t)key->size);
    put_bytes(out, key->bytes, key->size);
}

JNIEXPORT jbyteArray JNICALL Java_com_basstok_app_secure_OmemoNative_encrypt(
    JNIEnv *env, jobject self, jlong value, jbyteArray identity_bytes,
    jbyteArray bundle_bytes, jbyteArray cleartext) {
    (void)self;
    struct input identity = {0}, bundle = {0}, body = {0};
    struct basstok_omemo_bob initial;
    struct basstok_omemo_key key = {0};
    uint8_t iv[BasstokOmemoIv];
    struct input encoded = {0};
    jbyteArray result = NULL;
    if (!value ||
        !read_bytes(env, identity_bytes, BasstokOmemoPublicKey, BasstokOmemoPublicKey, &identity) ||
        !read_bytes(env, bundle_bytes, 0, 8 + 2 * BasstokOmemoPublicKey + BasstokOmemoSignature, &bundle) ||
        (bundle.size && !parse_initial_key(&bundle, &initial)) ||
        !read_bytes(env, cleartext, 1, BasstokOmemoMaxBody, &body)) goto done;
    encoded.size = 5 + BasstokOmemoMaxKey + sizeof(iv) + body.size;
    encoded.data = OPENSSL_malloc(encoded.size);
    if (!encoded.data) goto done;
    uint8_t *payload = encoded.data + 5 + BasstokOmemoMaxKey + sizeof(iv);
    if (basstok_omemo_encrypt(handle(value), identity.data, bundle.size ? &initial : NULL,
                              body.data, body.size, payload, iv, &key)) goto done;
    uint8_t *out = encoded.data;
    put_envelope(&out, &key);
    put_bytes(&out, iv, sizeof(iv));
    memmove(out, payload, body.size);
    result = make_bytes(env, encoded.data, (size_t)(out - encoded.data) + body.size);
done:
    discard(&identity);
    discard(&bundle);
    discard(&body);
    discard(&encoded);
    return result;
}

JNIEXPORT jbyteArray JNICALL Java_com_basstok_app_secure_OmemoNative_decrypt(
    JNIEnv *env, jobject self, jlong value, jbyteArray identity_bytes, jboolean prekey,
    jbyteArray key_bytes, jbyteArray iv_bytes, jbyteArray payload_bytes) {
    (void)self;
    struct input identity = {0}, key_input = {0}, iv = {0}, payload = {0}, encoded = {0};
    struct basstok_omemo_key key = {0}, heartbeat = {0};
    jbyteArray result = NULL;
    if (!value ||
        !read_bytes(env, identity_bytes, BasstokOmemoPublicKey, BasstokOmemoPublicKey, &identity) ||
        !read_bytes(env, key_bytes, 1, BasstokOmemoMaxKey, &key_input) ||
        !read_bytes(env, iv_bytes, BasstokOmemoIv, BasstokOmemoLegacyIv, &iv) ||
        !read_bytes(env, payload_bytes, 0, BasstokOmemoMaxBody, &payload)) goto done;
    key.prekey = prekey;
    key.size = key_input.size;
    memcpy(key.bytes, key_input.data, key.size);
    encoded.size = 5 + BasstokOmemoMaxKey + payload.size;
    encoded.data = OPENSSL_malloc(encoded.size);
    if (!encoded.data) goto done;
    uint8_t *cleartext = encoded.data + 5 + BasstokOmemoMaxKey;
    if (basstok_omemo_decrypt(handle(value), identity.data, payload.data, payload.size,
                              iv.data, iv.size, &key, cleartext, &heartbeat)) goto done;
    uint8_t *out = encoded.data;
    put_envelope(&out, &heartbeat);
    memmove(out, cleartext, payload.size);
    result = make_bytes(env, encoded.data, (size_t)(out - encoded.data) + payload.size);
done:
    discard(&identity);
    discard(&key_input);
    discard(&iv);
    discard(&payload);
    discard(&encoded);
    return result;
}

JNIEXPORT jlong JNICALL Java_com_basstok_app_secure_OmemoNative_createPayload(
    JNIEnv *env, jobject self, jbyteArray cleartext, jbyteArray encrypted) {
    (void)self;
    struct input body = {0}, output = {0};
    struct basstok_omemo_payload *payload = NULL;
    if (!encrypted || !read_bytes(env, cleartext, 1, BasstokOmemoMaxBody, &body)) goto done;
    output.size = BasstokOmemoIv + body.size;
    if ((*env)->GetArrayLength(env, encrypted) != (jsize)output.size) goto done;
    output.data = OPENSSL_malloc(output.size);
    if (!output.data) goto done;
    payload = basstok_omemo_create_payload(body.data, body.size, output.data + BasstokOmemoIv, output.data);
    if (!payload) goto done;
    (*env)->SetByteArrayRegion(env, encrypted, 0, (jsize)output.size, (const jbyte *)output.data);
    if ((*env)->ExceptionCheck(env)) {
        basstok_omemo_close_payload(payload);
        payload = NULL;
    }
done:
    discard(&body);
    discard(&output);
    return (jlong)(intptr_t)payload;
}

JNIEXPORT void JNICALL Java_com_basstok_app_secure_OmemoNative_closePayload(
    JNIEnv *env, jobject self, jlong payload) {
    (void)env;
    (void)self;
    basstok_omemo_close_payload((struct basstok_omemo_payload *)(intptr_t)payload);
}

JNIEXPORT jbyteArray JNICALL Java_com_basstok_app_secure_OmemoNative_wrapPayload(
    JNIEnv *env, jobject self, jlong value, jbyteArray identity_bytes,
    jbyteArray bundle_bytes, jlong payload) {
    (void)self;
    struct input identity = {0}, bundle = {0};
    struct basstok_omemo_bob initial;
    struct basstok_omemo_key key = {0};
    uint8_t encoded[5 + BasstokOmemoMaxKey];
    jbyteArray result = NULL;
    if (!value || !payload ||
        !read_bytes(env, identity_bytes, BasstokOmemoPublicKey, BasstokOmemoPublicKey, &identity) ||
        !read_bytes(env, bundle_bytes, 0, 8 + 2 * BasstokOmemoPublicKey + BasstokOmemoSignature, &bundle) ||
        (bundle.size && !parse_initial_key(&bundle, &initial))) goto done;
    if (basstok_omemo_wrap_payload(handle(value), identity.data, bundle.size ? &initial : NULL,
                                  (const struct basstok_omemo_payload *)(intptr_t)payload, &key)) goto done;
    uint8_t *out = encoded;
    put_envelope(&out, &key);
    result = make_bytes(env, encoded, (size_t)(out - encoded));
done:
    discard(&identity);
    discard(&bundle);
    return result;
}
